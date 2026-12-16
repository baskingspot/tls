//! AEAD cipher wrapper for TLS 1.3.
//!
//! TLS 1.3 mandates three AEAD cipher suites (RFC 8446 §9.1):
//!   - TLS_AES_128_GCM_SHA256
//!   - TLS_AES_256_GCM_SHA384
//!   - TLS_CHACHA20_POLY1305_SHA256
//!
//! All three share the same tag length (16 bytes) and nonce length (12 bytes).
//! Keys are derived during the handshake and held for the connection lifetime.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const backend = @import("crypto");
const stdx = @import("stdx");

const CipherSuite = @import("cipher_suite.zig").CipherSuite;
const memx = @import("memx.zig");

pub const nonce_len = 12;
pub const Nonce = stdx.mem.Array(nonce_len);
pub const Iv = stdx.mem.Array(nonce_len);

const NonceVec = @Vector(nonce_len, u8);

/// Construct the per-record nonce by XORing the IV with the sequence number.
///
/// The sequence number is right-aligned as a big-endian u64 in a 12-byte
/// buffer (zero-padded on the left), then XORed with the IV.
///
/// RFC 8446 §5.3
pub fn construct(iv: *const Iv, seq: u64) Nonce {
    var padded: [nonce_len]u8 = @splat(0);
    padded[4..12].* = memx.toBytes(u64, seq);

    const a: NonceVec = iv.data;
    const b: NonceVec = padded;
    return .init(@as([nonce_len]u8, a ^ b));
}

comptime {
    assert(@sizeOf(Nonce) == 12);
}

/// Authentication tag — 16 bytes for all TLS 1.3 ciphers.
pub const tag_len = 16;
pub const Tag = stdx.mem.Array(tag_len);
pub const EncryptContext = backend.aead.EncryptContext;
pub const DecryptContext = backend.aead.DecryptContext;

pub const Aes128GcmKey = stdx.mem.Array(16);
pub const Aes256GcmKey = stdx.mem.Array(32);
pub const ChaCha20Poly1305Key = stdx.mem.Array(32);

pub const Error = error{
    AuthenticationFailed,
    AeadSetupFailed,
    AeadEncryptFailed,
    InputAliasesOutput,
    MessageTooLong,
    SliceLengthMismatch,
};

/// RFC 8446 §5.5 — maximum records protected under one traffic key.
pub fn keyUsageLimit(suite: CipherSuite) u64 {
    return switch (suite) {
        .aes_128_gcm_sha256, .aes_256_gcm_sha384 => 1 << 24,
        .chacha20_poly1305_sha256 => 1 << 36,
    };
}

/// A cipher context holding the key for one direction of a TLS connection.
pub const Aead = union(CipherSuite) {
    aes_128_gcm_sha256: Aes128GcmKey,
    chacha20_poly1305_sha256: ChaCha20Poly1305Key,
    aes_256_gcm_sha384: Aes256GcmKey,

    pub fn suite(self: *const Aead) CipherSuite {
        return switch (self.*) {
            .aes_128_gcm_sha256 => .aes_128_gcm_sha256,
            .aes_256_gcm_sha384 => .aes_256_gcm_sha384,
            .chacha20_poly1305_sha256 => .chacha20_poly1305_sha256,
        };
    }

    pub fn secureZero(self: *Aead) void {
        std.crypto.secureZero(u8, std.mem.asBytes(self));
    }

    pub fn keyBytes(self: *const Aead) []const u8 {
        return switch (self.*) {
            inline else => |*key| &key.data,
        };
    }

    /// Encrypt `plaintext` into `ciphertext` and write the authentication tag.
    /// `ciphertext` must be the same length as `plaintext`.
    /// `ad` is authenticated but not encrypted (the TLS record header).
    pub fn encrypt(
        self: *const Aead,
        ctx: *Context,
        ciphertext: []u8,
        tag: *Tag,
        plaintext: []const u8,
        ad: []const u8,
        npub: *const Nonce,
    ) Error!void {
        _ = self;
        if (ciphertext.len != plaintext.len) return error.SliceLengthMismatch;
        backend.aead.encrypt(
            &ctx.inner,
            ciphertext,
            &tag.data,
            plaintext,
            ad,
            &npub.data,
        ) catch |err| return mapBackendError(err);
    }

    /// Decrypt `ciphertext` into `plaintext` and verify the authentication tag.
    /// `plaintext` must be the same length as `ciphertext`.
    ///
    /// Returns `error.AuthenticationFailed` if the tag does not verify.
    /// Exact in-place decryption is supported. Any other input/output overlap
    /// returns `error.InputAliasesOutput`. On authentication failure, the whole
    /// `plaintext` output slice is securely zeroed. Argument errors leave it unchanged.
    pub fn decrypt(
        self: *const Aead,
        ctx: *Context,
        plaintext: []u8,
        ciphertext: []const u8,
        tag: *const Tag,
        ad: []const u8,
        npub: *const Nonce,
    ) Error!void {
        _ = self;
        if (plaintext.len != ciphertext.len) return error.SliceLengthMismatch;
        backend.aead.decrypt(
            &ctx.inner,
            plaintext,
            ciphertext,
            &tag.data,
            ad,
            &npub.data,
        ) catch |err| return mapBackendError(err);
    }
};

/// Map the crypto backend's AEAD error set into the engine's.
///
/// Every call site checks matching input and output lengths first, so the
/// backend's duplicate length check cannot fire.
fn mapBackendError(err: backend.aead.Error) Error {
    return switch (err) {
        error.InputOutputLengthMismatch => unreachable,
        error.AuthenticationFailed => error.AuthenticationFailed,
        error.AeadSetupFailed => error.AeadSetupFailed,
        error.AeadEncryptFailed => error.AeadEncryptFailed,
        error.InputAliasesOutput => error.InputAliasesOutput,
        error.MessageTooLong => error.MessageTooLong,
    };
}

fn toProvider(suite: CipherSuite) backend.AeadAlgorithm {
    return switch (suite) {
        .aes_128_gcm_sha256 => .aes_128_gcm,
        .aes_256_gcm_sha384 => .aes_256_gcm,
        .chacha20_poly1305_sha256 => .chacha20_poly1305,
    };
}

pub const Context = struct {
    inner: backend.aead.Context,

    pub fn init(aead: *const Aead) Error!Context {
        const inner = backend.aead.init(toProvider(aead.suite()), aead.keyBytes()) catch |err|
            return mapBackendError(err);
        return .{ .inner = inner };
    }

    pub fn deinit(self: *Context) void {
        backend.aead.deinit(&self.inner);
        self.* = undefined;
    }
};

/// One unidirectional encrypt context keyed by `key_bytes`. OpenSSL allocates
/// a single EVP_CIPHER_CTX; AWS-LC, BoringSSL, and native share the same
/// handle storage across both directions.
pub fn initEncryptContext(
    suite: CipherSuite,
    key_bytes: []const u8,
) Error!EncryptContext {
    return EncryptContext.init(toProvider(suite), key_bytes) catch |err|
        return mapBackendError(err);
}

/// One unidirectional decrypt context keyed by `key_bytes`.
pub fn initDecryptContext(
    suite: CipherSuite,
    key_bytes: []const u8,
) Error!DecryptContext {
    return DecryptContext.init(toProvider(suite), key_bytes) catch |err|
        return mapBackendError(err);
}

/// Encrypt under a directional context. Callers must pass equal plaintext and
/// ciphertext lengths.
pub fn encryptWith(
    ctx: *EncryptContext,
    ciphertext: []u8,
    tag: *Tag,
    plaintext: []const u8,
    ad: []const u8,
    npub: *const Nonce,
) Error!void {
    if (ciphertext.len != plaintext.len) return error.SliceLengthMismatch;
    ctx.encrypt(ciphertext, &tag.data, plaintext, ad, &npub.data) catch |err|
        return mapBackendError(err);
}

/// Decrypt under a directional context. Callers must pass equal ciphertext and
/// plaintext lengths.
pub fn decryptWith(
    ctx: *DecryptContext,
    plaintext: []u8,
    ciphertext: []const u8,
    tag: *const Tag,
    ad: []const u8,
    npub: *const Nonce,
) Error!void {
    if (plaintext.len != ciphertext.len) return error.SliceLengthMismatch;
    ctx.decrypt(plaintext, ciphertext, &tag.data, ad, &npub.data) catch |err|
        return mapBackendError(err);
}

// RFC 8446 §9.1 — mandatory cipher suites

// RFC 8446 §5.2 — AEAD input and output fragments have equal lengths.
test "encrypt: rejects mismatched plaintext and ciphertext lengths" {
    const key: Aes128GcmKey = .init(@splat(0xab));
    const iv: Iv = .init(@splat(0xcd));
    const npub = construct(&iv, 0);
    const plaintext: [16]u8 = @splat(0x42);

    var backing: [64]u8 = @splat(0);
    var tag: Tag = undefined;
    const aead: Aead = .{ .aes_128_gcm_sha256 = key };
    var ctx: Context = try .init(&aead);
    defer ctx.deinit();

    try testing.expectError(
        error.SliceLengthMismatch,
        aead.encrypt(&ctx, backing[0..1], &tag, &plaintext, "", &npub),
    );
}

// RFC 8446 §5.2 — AEAD input and output fragments have equal lengths.
test "decrypt: rejects mismatched plaintext and ciphertext lengths" {
    const key: Aes128GcmKey = .init(@splat(0xab));
    const iv: Iv = .init(@splat(0xcd));
    const npub = construct(&iv, 0);
    const plaintext: [16]u8 = @splat(0x42);

    var ciphertext: [plaintext.len]u8 = undefined;
    const initial: [64]u8 = @splat(0xa5);
    var backing = initial;
    var tag: Tag = undefined;
    const aead: Aead = .{ .aes_128_gcm_sha256 = key };
    var ctx: Context = try .init(&aead);
    defer ctx.deinit();
    try aead.encrypt(&ctx, &ciphertext, &tag, &plaintext, "", &npub);

    try testing.expectError(
        error.SliceLengthMismatch,
        aead.decrypt(&ctx, backing[0..1], &ciphertext, &tag, "", &npub),
    );
    try testing.expectEqualSlices(u8, &initial, &backing);
}

test "Aes128Gcm: encrypt/decrypt round-trip" {
    const key: Aes128GcmKey = .init(@splat(0xab));
    const iv: Iv = .init(@splat(0xcd));
    const npub = construct(&iv, 0);
    const ad = "header";
    const plaintext = "hello world";

    var ciphertext: [plaintext.len]u8 = undefined;
    var tag: Tag = undefined;
    const aead: Aead = .{ .aes_128_gcm_sha256 = key };
    var ctx: Context = try .init(&aead);
    defer ctx.deinit();
    try aead.encrypt(&ctx, &ciphertext, &tag, plaintext, ad, &npub);

    var decrypted: [plaintext.len]u8 = undefined;
    try aead.decrypt(&ctx, &decrypted, &ciphertext, &tag, ad, &npub);
    try testing.expectEqualSlices(u8, plaintext, &decrypted);
}

test "Aes256Gcm: encrypt/decrypt round-trip" {
    const key: Aes256GcmKey = .init(@splat(0xab));
    const iv: Iv = .init(@splat(0xcd));
    const npub = construct(&iv, 0);
    const ad = "header";
    const plaintext = "hello world";

    var ciphertext: [plaintext.len]u8 = undefined;
    var tag: Tag = undefined;
    const aead: Aead = .{ .aes_256_gcm_sha384 = key };
    var ctx: Context = try .init(&aead);
    defer ctx.deinit();
    try aead.encrypt(&ctx, &ciphertext, &tag, plaintext, ad, &npub);

    var decrypted: [plaintext.len]u8 = undefined;
    try aead.decrypt(&ctx, &decrypted, &ciphertext, &tag, ad, &npub);
    try testing.expectEqualSlices(u8, plaintext, &decrypted);
}

test "ChaCha20Poly1305: encrypt/decrypt round-trip" {
    const key: ChaCha20Poly1305Key = .init(@splat(0xab));
    const iv: Iv = .init(@splat(0xcd));
    const npub = construct(&iv, 0);
    const ad = "header";
    const plaintext = "hello world";

    var ciphertext: [plaintext.len]u8 = undefined;
    var tag: Tag = undefined;
    const aead: Aead = .{ .chacha20_poly1305_sha256 = key };
    var ctx: Context = try .init(&aead);
    defer ctx.deinit();
    try aead.encrypt(&ctx, &ciphertext, &tag, plaintext, ad, &npub);

    var decrypted: [plaintext.len]u8 = undefined;
    try aead.decrypt(&ctx, &decrypted, &ciphertext, &tag, ad, &npub);
    try testing.expectEqualSlices(u8, plaintext, &decrypted);
}

// RFC 8439 §2.8.2 — ChaCha20-Poly1305 AEAD construction test vector
test "ChaCha20Poly1305: RFC 8439 known-answer vector" {
    const key: ChaCha20Poly1305Key = .init(stdx.fmt.comptimeHex(
        "808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f",
    ));
    const npub: Nonce = .init(stdx.fmt.comptimeHex("070000004041424344454647"));
    const ad = stdx.fmt.comptimeHex("50515253c0c1c2c3c4c5c6c7");
    const plaintext = stdx.fmt.comptimeHex(
        "4c616469657320616e642047656e746c656d656e206f662074686520636c61737320" ++
            "6f66202739393a204966204920636f756c64206f6666657220796f75206f6e6c7920" ++
            "6f6e652074697020666f7220746865206675747572652c2073756e73637265656e20" ++
            "776f756c642062652069742e",
    );
    const expected_ciphertext = stdx.fmt.comptimeHex(
        "d31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d" ++
            "63dbea45e8ca9671282fafb69da92728b1a71de0a9e060b2905d6a5b67ecd3b" ++
            "3692ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585808b4831" ++
            "d7bc3ff4def08e4b7a9de576d26586cec64b6116",
    );
    const expected_tag = stdx.fmt.comptimeHex("1ae10b594f09e26a7e902ecbd0600691");

    var ciphertext: [plaintext.len]u8 = undefined;
    var tag: Tag = undefined;
    const aead: Aead = .{ .chacha20_poly1305_sha256 = key };
    var ctx: Context = try .init(&aead);
    defer ctx.deinit();
    try aead.encrypt(&ctx, &ciphertext, &tag, &plaintext, &ad, &npub);

    try testing.expectEqualSlices(u8, &expected_ciphertext, &ciphertext);
    try testing.expectEqualSlices(u8, &expected_tag, &tag.data);

    var decrypted: [plaintext.len]u8 = undefined;
    try aead.decrypt(&ctx, &decrypted, &ciphertext, &tag, &ad, &npub);
    try testing.expectEqualSlices(u8, &plaintext, &decrypted);
}

// RFC 8439 §2.8 — empty plaintext authenticates AAD and lengths.
test "ChaCha20Poly1305: empty plaintext known-answer vector" {
    const key: ChaCha20Poly1305Key = .init(stdx.fmt.comptimeHex(
        "1c9240a5eb55d38af333888604f6b5f0473917c1402b80099dca5cbc207075c0",
    ));
    const npub: Nonce = .init(stdx.fmt.comptimeHex("000000000102030405060708"));
    const ad = stdx.fmt.comptimeHex("f33388860000000000004e91");
    const expected_tag = stdx.fmt.comptimeHex("66f09890d77129cc79e1ed577bd95c04");

    var tag: Tag = undefined;
    const aead: Aead = .{ .chacha20_poly1305_sha256 = key };
    var ctx: Context = try .init(&aead);
    defer ctx.deinit();
    try aead.encrypt(&ctx, &.{}, &tag, &.{}, &ad, &npub);
    try testing.expectEqualSlices(u8, &expected_tag, &tag.data);
    try aead.decrypt(&ctx, &.{}, &.{}, &tag, &ad, &npub);
}

// RFC 8439 §2.8 — ChaCha20-Poly1305 rejects forged ciphertexts.
test "ChaCha20Poly1305: authentication failure on tampered ciphertext" {
    const key: ChaCha20Poly1305Key = .init(@splat(0x01));
    const iv: Iv = .init(@splat(0x02));
    const npub = construct(&iv, 0);
    const ad = "header";
    const plaintext = "secret";

    var ciphertext: [plaintext.len]u8 = undefined;
    var tag: Tag = undefined;
    const aead: Aead = .{ .chacha20_poly1305_sha256 = key };
    var ctx: Context = try .init(&aead);
    defer ctx.deinit();
    try aead.encrypt(&ctx, &ciphertext, &tag, plaintext, ad, &npub);

    ciphertext[0] ^= 0xff;
    var decrypted: [plaintext.len]u8 = undefined;
    try testing.expectError(
        error.AuthenticationFailed,
        aead.decrypt(&ctx, &decrypted, &ciphertext, &tag, ad, &npub),
    );
}

// RFC 8439 §2.8 — ChaCha20-Poly1305 rejects forged tags.
test "ChaCha20Poly1305: authentication failure on tampered tag" {
    const key: ChaCha20Poly1305Key = .init(@splat(0x01));
    const iv: Iv = .init(@splat(0x02));
    const npub = construct(&iv, 0);
    const ad = "header";
    const plaintext = "secret";

    var ciphertext: [plaintext.len]u8 = undefined;
    var tag: Tag = undefined;
    const aead: Aead = .{ .chacha20_poly1305_sha256 = key };
    var ctx: Context = try .init(&aead);
    defer ctx.deinit();
    try aead.encrypt(&ctx, &ciphertext, &tag, plaintext, ad, &npub);

    tag.data[0] ^= 0xff;
    var decrypted: [plaintext.len]u8 = undefined;
    try testing.expectError(
        error.AuthenticationFailed,
        aead.decrypt(&ctx, &decrypted, &ciphertext, &tag, ad, &npub),
    );
}

// RFC 8439 §2.8 — ChaCha20-Poly1305 authenticates associated data.
test "ChaCha20Poly1305: authentication failure on tampered ad" {
    const key: ChaCha20Poly1305Key = .init(@splat(0x01));
    const iv: Iv = .init(@splat(0x02));
    const npub = construct(&iv, 0);
    const plaintext = "secret";

    var ciphertext: [plaintext.len]u8 = undefined;
    var tag: Tag = undefined;
    const aead: Aead = .{ .chacha20_poly1305_sha256 = key };
    var ctx: Context = try .init(&aead);
    defer ctx.deinit();
    try aead.encrypt(&ctx, &ciphertext, &tag, plaintext, "header", &npub);

    var decrypted: [plaintext.len]u8 = undefined;
    try testing.expectError(
        error.AuthenticationFailed,
        aead.decrypt(&ctx, &decrypted, &ciphertext, &tag, "HEADER", &npub),
    );
}

test "decrypt: authentication failure on tampered ciphertext" {
    const key: Aes128GcmKey = .init(@splat(0x01));
    const iv: Iv = .init(@splat(0x02));
    const npub = construct(&iv, 0);
    const ad = "header";
    const plaintext = "secret";

    var ciphertext: [plaintext.len]u8 = undefined;
    var tag: Tag = undefined;
    const aead: Aead = .{ .aes_128_gcm_sha256 = key };
    var ctx: Context = try .init(&aead);
    defer ctx.deinit();
    try aead.encrypt(&ctx, &ciphertext, &tag, plaintext, ad, &npub);

    ciphertext[0] ^= 0xff;
    var decrypted: [plaintext.len]u8 = undefined;
    try testing.expectError(
        error.AuthenticationFailed,
        aead.decrypt(&ctx, &decrypted, &ciphertext, &tag, ad, &npub),
    );
}

test "decrypt: authentication failure on tampered tag" {
    const key: Aes128GcmKey = .init(@splat(0x01));
    const iv: Iv = .init(@splat(0x02));
    const npub = construct(&iv, 0);
    const ad = "header";
    const plaintext = "secret";

    var ciphertext: [plaintext.len]u8 = undefined;
    var tag: Tag = undefined;
    const aead: Aead = .{ .aes_128_gcm_sha256 = key };
    var ctx: Context = try .init(&aead);
    defer ctx.deinit();
    try aead.encrypt(&ctx, &ciphertext, &tag, plaintext, ad, &npub);

    tag.data[0] ^= 0xff;
    var decrypted: [plaintext.len]u8 = undefined;
    try testing.expectError(
        error.AuthenticationFailed,
        aead.decrypt(&ctx, &decrypted, &ciphertext, &tag, ad, &npub),
    );
}

test "decrypt: authentication failure on tampered ad" {
    const key: Aes128GcmKey = .init(@splat(0x01));
    const iv: Iv = .init(@splat(0x02));
    const npub = construct(&iv, 0);
    const plaintext = "secret";

    var ciphertext: [plaintext.len]u8 = undefined;
    var tag: Tag = undefined;
    const aead: Aead = .{ .aes_128_gcm_sha256 = key };
    var ctx: Context = try .init(&aead);
    defer ctx.deinit();
    try aead.encrypt(&ctx, &ciphertext, &tag, plaintext, "header", &npub);

    var decrypted: [plaintext.len]u8 = undefined;
    try testing.expectError(
        error.AuthenticationFailed,
        aead.decrypt(&ctx, &decrypted, &ciphertext, &tag, "HEADER", &npub),
    );
}

// RFC 8446 §5.3 — nonce construction
test "construct: seq 0 is just the IV" {
    const iv: Iv = .init(.{
        0x00, 0x01, 0x02, 0x03, 0x04, 0x05,
        0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b,
    });
    const nonce = construct(&iv, 0);
    try testing.expectEqualSlices(u8, &iv.data, &nonce.data);
}

test "construct: seq increments flip the right bytes" {
    const iv: Iv = .zero;
    try testing.expectEqual(Nonce.init(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }), construct(&iv, 1));
    try testing.expectEqual(
        Nonce.init(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255 }),
        construct(&iv, 255),
    );
    try testing.expectEqual(
        Nonce.init(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0 }),
        construct(&iv, 256),
    );
}

test "construct: XOR with non-zero IV" {
    const iv: Iv = .init(@splat(0xff));
    try testing.expectEqual(
        Nonce.init(.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xfe }),
        construct(&iv, 1),
    );
}

test "construct: seq max u64 produces expected nonce" {
    const iv: Iv = .zero;
    try testing.expectEqual(
        Nonce.init(.{ 0, 0, 0, 0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }),
        construct(&iv, 0xffffffffffffffff),
    );
}
