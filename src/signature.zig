//! Signature helpers for TLS 1.3 CertificateVerify.
const std = @import("std");
const testing = std.testing;
const assert = std.debug.assert;
const mem = std.mem;
const secureZero = std.crypto.secureZero;
const Ed25519 = std.crypto.sign.Ed25519;

const backend = @import("crypto");
const capabilities = @import("capabilities.zig");
const memx = @import("memx.zig");
const signature_scheme = @import("signature_scheme.zig");
const SignatureScheme = signature_scheme.SignatureScheme;
pub const OfferedCertificateSchemes = signature_scheme.OfferedCertificateSchemes;
pub const max_certificate_signature_schemes = signature_scheme.max_certificate_signature_schemes;

/// The libcrypto loader names RSA keys and a richer error taxonomy; the native
/// loader rejects RSA outright. Loader tests that assert libcrypto behaviour
/// skip on native; the crypto repo owns the native loader's own tests (#249).
fn skipNativeLoader() error{SkipZigTest}!void {
    if (capabilities.active_backend == .native) return error.SkipZigTest;
}

const LegacySignatureError = error{
    BufferTooShort,
    InvalidEncoding,
    LibcryptoFailed,
    SignatureVerificationFailed,
    UnsupportedSignatureScheme,
};
const NativeSignatureExtras = error{UnsupportedPrimitive};
const NativeKeyLoadExtras = error{
    CurveMismatch,
    EncryptedPrivateKeyUnsupported,
    InvalidDer,
    InvalidPemEncoding,
    InvalidPrivateKey,
    PemLabelMismatch,
    PrivateKeyTooLarge,
    PublicKeyMismatch,
    RsaUnsupported,
    UnsupportedCurve,
    UnsupportedKeyAlgorithm,
    UnsupportedPemLabel,
    UnsupportedPointFormat,
};
pub const ExplicitLoadError = if (backend.active == .native)
    LegacySignatureError || NativeSignatureExtras || NativeKeyLoadExtras
else
    LegacySignatureError;

pub const SignError = if (backend.active == .native)
    LegacySignatureError || NativeSignatureExtras || error{DeterministicNonceUnsupported}
else
    LegacySignatureError || error{DeterministicNonceUnsupported};
pub const ScalarKeyError = if (backend.active == .native)
    LegacySignatureError || NativeSignatureExtras || error{InvalidPrivateKey}
else
    LegacySignatureError;
pub const NonceMode = backend.sign.NonceMode;

const ProviderSchemeError = if (backend.active == .native)
    error{ UnsupportedPrimitive, LibcryptoFailed, UnsupportedSignatureScheme }
else
    error{ LibcryptoFailed, UnsupportedSignatureScheme };

fn toProvider(
    scheme: SignatureScheme,
) ProviderSchemeError!backend.SignatureAlgorithm {
    return switch (scheme) {
        .ecdsa_secp256r1_sha256 => .ecdsa_p256_sha256,
        .ecdsa_secp384r1_sha384 => .ecdsa_p384_sha384,
        .ecdsa_secp521r1_sha512 => .ecdsa_p521_sha512,
        .rsa_pss_rsae_sha256 => .rsa_pss_sha256,
        .rsa_pss_rsae_sha384 => .rsa_pss_sha384,
        .rsa_pss_rsae_sha512 => .rsa_pss_sha512,
        .ed25519 => .ed25519,
        .rsa_pkcs1_sha256, .rsa_pkcs1_sha384, .rsa_pkcs1_sha512 => if (backend.active == .native)
            error.UnsupportedPrimitive
        else
            error.UnsupportedSignatureScheme,
        else => if (backend.active == .native)
            error.LibcryptoFailed
        else
            error.UnsupportedSignatureScheme,
    };
}

pub fn fromProvider(scheme: backend.SignatureAlgorithm) SignatureScheme {
    return switch (scheme) {
        .ecdsa_p256_sha256 => .ecdsa_secp256r1_sha256,
        .ecdsa_p384_sha384 => .ecdsa_secp384r1_sha384,
        .ecdsa_p521_sha512 => .ecdsa_secp521r1_sha512,
        .rsa_pss_sha256 => .rsa_pss_rsae_sha256,
        .rsa_pss_sha384 => .rsa_pss_rsae_sha384,
        .rsa_pss_sha512 => .rsa_pss_rsae_sha512,
        .ed25519 => .ed25519,
    };
}

/// `fromPemAuto` load failure: the explicit loader errors plus the
/// scheme-inference rejection (#112). `fromPem` and `fromDer` return
/// `backend.sign.LoadError` directly, so this alias adds
/// `UnsupportedKeyScheme` only to automatic loading.
pub const LoadError = ExplicitLoadError || error{UnsupportedKeyScheme};

/// `pairsWith` contract (#113): the leaf parsed but its key does not pair
/// with the loaded private key (`CertificateKeyMismatch`), or the DER is
/// not parseable X.509 (`InvalidCertificate`).
pub const PairError = error{ CertificateKeyMismatch, InvalidCertificate };

pub const Signer = struct {
    scheme: SignatureScheme,
    context: *anyopaque,
    sign: *const fn (context: *anyopaque, msg: []const u8, out: []u8) SignError![]const u8,
};

/// Explicit PrivateKey loads can pin these CertificateVerify schemes. A peer
/// offers them independently from the active backend's own advertisement list.
const signable_certificate_verify_schemes = [_]SignatureScheme{
    .ecdsa_secp256r1_sha256,
    .ecdsa_secp384r1_sha384,
    .rsa_pss_rsae_sha256,
    .rsa_pss_rsae_sha384,
    .rsa_pss_rsae_sha512,
    .ed25519,
};

/// TLS 1.3 CertificateVerify schemes from a peer's signature_algorithms.
/// Retain the mask instead of slices into a transient handshake record.
pub const OfferedSchemes = struct {
    set: std.bit_set.Integer(signable_certificate_verify_schemes.len),

    pub const empty: OfferedSchemes = .{ .set = .empty };

    pub fn clear(self: *OfferedSchemes) void {
        self.set.unsetAll();
    }

    /// Capture a validated, big-endian SignatureScheme vector.
    pub fn capture(self: *OfferedSchemes, wire_schemes: []const u8) void {
        assert(wire_schemes.len % 2 == 0);
        self.clear();
        var i: usize = 0;
        while (i < wire_schemes.len) : (i += 2) {
            const value = memx.readInt(u16, wire_schemes[i..][0..2]);
            const scheme: SignatureScheme = @fromBackingInt(value);
            const index = schemeIndex(scheme) orelse continue;
            self.set.set(index);
        }
    }

    pub fn contains(self: OfferedSchemes, scheme: SignatureScheme) bool {
        const index = schemeIndex(scheme) orelse return false;
        return self.set.isSet(index);
    }

    fn schemeIndex(scheme: SignatureScheme) ?usize {
        for (signable_certificate_verify_schemes, 0..) |supported, index| {
            if (scheme == supported) return index;
        }
        return null;
    }
};

// RFC 8446 §4.2.3 — explicit RSA-PSS-SHA512 credentials remain negotiable when
// the client offers 0x0806, even though the backend advertises no such scheme.
test "OfferedSchemes: captures an explicitly signable but unadvertised scheme" {
    var offered: OfferedSchemes = .empty;
    offered.capture(&.{ 0x04, 0x03, 0x08, 0x06 });
    try testing.expect(offered.contains(.ecdsa_secp256r1_sha256));
    try testing.expect(offered.contains(.rsa_pss_rsae_sha512));
    try testing.expect(!offered.contains(.rsa_pss_rsae_sha384));
}

pub const PrivateKey = struct {
    scheme: SignatureScheme,
    key: backend.sign.pkey,
    /// RFC 6979 nonce strategy (baskingspot/tls#82): `.deterministic`
    /// makes identical ECDSA key and message yield identical signature bytes
    /// for byte-reproducible seeded transcripts on every backend. RSA-PSS
    /// rejects that mode rather than silently signing with a random nonce.
    /// Ed25519 is deterministic PureEdDSA under RFC 8032 in either mode.
    nonce_mode: NonceMode,

    pub fn fromDer(scheme: SignatureScheme, der: []const u8) ExplicitLoadError!PrivateKey {
        const key = backend.sign.privateKeyFromDer(der) catch |err| {
            if (err == error.UnsupportedSignatureAlgorithm)
                return error.UnsupportedSignatureScheme;
            return @errorCast(err);
        };
        return .{ .scheme = scheme, .key = key, .nonce_mode = .random };
    }

    pub fn fromPem(scheme: SignatureScheme, pem: []const u8) ExplicitLoadError!PrivateKey {
        const key = backend.sign.privateKeyFromPem(pem) catch |err| {
            if (err == error.UnsupportedSignatureAlgorithm)
                return error.UnsupportedSignatureScheme;
            return @errorCast(err);
        };
        return .{ .scheme = scheme, .key = key, .nonce_mode = .random };
    }

    /// RFC 8446 §4.2.3 — infer the CertificateVerify scheme from the loaded
    /// key (#112). The explicit `fromPem` stays caller-pins-scheme; this
    /// path derives the scheme from the key's exact type and curve, then
    /// gates it against the active backend's advertised CertificateVerify
    /// schemes. A key the backend loads but cannot sign (P-521 today) fails
    /// here with `error.UnsupportedKeyScheme`, at load time instead of at the
    /// first handshake signature.
    pub fn fromPemAuto(pem: []const u8) LoadError!PrivateKey {
        var key = backend.sign.privateKeyFromPem(pem) catch |err| {
            if (err == error.UnsupportedSignatureAlgorithm)
                return error.UnsupportedSignatureScheme;
            return @errorCast(err);
        };
        // Two fallible steps: a scheme-rejected key must not leak the
        // loaded EVP_PKEY.
        errdefer backend.sign.freeKey(&key);
        const scheme = fromProvider(try backend.sign.keyScheme(key));
        if (!capabilities.supportsCertificateVerifyScheme(scheme))
            return error.UnsupportedKeyScheme;
        return .{ .scheme = scheme, .key = key, .nonce_mode = .random };
    }

    /// RFC 8446 §4.2.3 — DER counterpart to `fromPemAuto`. The backend owns
    /// PKCS#8/SEC1 parsing; this layer owns scheme inference and policy.
    pub fn fromDerAuto(der: []const u8) LoadError!PrivateKey {
        var key = backend.sign.privateKeyFromDer(der) catch |err| {
            if (err == error.UnsupportedSignatureAlgorithm)
                return error.UnsupportedSignatureScheme;
            return @errorCast(err);
        };
        errdefer backend.sign.freeKey(&key);
        const scheme = fromProvider(try backend.sign.keyScheme(key));
        if (!capabilities.supportsCertificateVerifyScheme(scheme))
            return error.UnsupportedKeyScheme;
        return .{ .scheme = scheme, .key = key, .nonce_mode = .random };
    }

    /// RFC 8410 §7 — wrap a 32-byte Ed25519 seed in its PKCS#8 PrivateKeyInfo
    /// encoding so every backend uses the same validated key-loading path.
    pub fn fromEd25519Seed(seed: *const [Ed25519.KeyPair.seed_length]u8) LoadError!PrivateKey {
        const prefix = [_]u8{
            0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06,
            0x03, 0x2b, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20,
        };
        var der: [prefix.len + Ed25519.KeyPair.seed_length]u8 = prefix ++ seed.*;
        defer secureZero(u8, &der);
        return fromDerAuto(&der);
    }

    pub fn fromP256Scalar(scalar: *const [32]u8) ScalarKeyError!PrivateKey {
        const key = backend.sign.privateKeyFromP256Scalar(scalar) catch |err| {
            if (err == error.UnsupportedSignatureAlgorithm)
                return error.UnsupportedSignatureScheme;
            return @errorCast(err);
        };
        return .{
            .scheme = .ecdsa_secp256r1_sha256,
            .key = key,
            .nonce_mode = .random,
        };
    }

    pub fn deinit(self: *PrivateKey) void {
        // Native wipes its inline key pair; libcrypto releases its provider key.
        backend.sign.freeKey(&self.key);
        self.* = undefined;
    }

    pub fn signer(self: *PrivateKey) Signer {
        return .{ .scheme = self.scheme, .context = self, .sign = signOpaque };
    }

    fn signOpaque(context: *anyopaque, msg: []const u8, out: []u8) SignError![]const u8 {
        const self: *PrivateKey = @ptrCast(@alignCast(context));
        return self.sign(msg, out);
    }

    pub fn sign(self: *const PrivateKey, msg: []const u8, out: []u8) SignError![]const u8 {
        if (self.scheme == .ed25519) return signEd25519(self, msg, out);
        const scheme = try toProvider(self.scheme);
        return backend.sign.sign(
            self.key,
            scheme,
            msg,
            out,
            self.nonce_mode,
        ) catch |err| switch (err) {
            error.UnsupportedSignatureAlgorithm => error.UnsupportedSignatureScheme,
            else => @errorCast(err),
        };
    }

    /// RFC 8446 §4.4.3 — the CertificateVerify signature must be made with
    /// the private key matching the end-entity certificate's public key
    /// (§4.4.2: the sender's certificate is first, so the leaf is element
    /// [0] of the chain). Explicit load-time validation for startup and
    /// certificate rotation (#113): `error.CertificateKeyMismatch` means
    /// the leaf parsed but the keys do not pair; `error.InvalidCertificate`
    /// means the input is not exactly one DER-encoded X.509 certificate —
    /// distinct outcomes, so a rotation log can tell a wrong pairing from a
    /// corrupt file. Both
    /// inputs are borrowed. Libcrypto owns and frees its parsed X509 inside
    /// the backend wrapper, while native parses DER without allocation. The
    /// private key is only read, so ownership and zeroization stay with
    /// `deinit`. Rotation lifetime: a
    /// `PrivateKey` must outlive every `Signer` it handed out — swap
    /// credentials only when no in-flight handshake holds the old signer.
    pub fn pairsWith(self: *const PrivateKey, leaf_cert_der: []const u8) PairError!void {
        const paired = backend.sign.privateKeyPairsWithCertificate(
            self.key,
            leaf_cert_der,
        ) catch |err| return switch (err) {
            error.InvalidEncoding => error.InvalidCertificate,
        };
        if (!paired) return error.CertificateKeyMismatch;
    }
};

/// Raw seed export is the libcrypto-family equivalent of the EC scalar export
/// used by the in-tree ECDSA signer. All three supported headers declare this
/// exact EVP symbol; no libssl or provider signing operation is involved.
extern fn EVP_PKEY_get_raw_private_key(
    key: *const anyopaque,
    out: [*]u8,
    out_len: *usize,
) c_int;
extern fn ERR_set_mark() c_int;
extern fn ERR_pop_to_mark() c_int;

/// RFC 8032 §5.1.6 — PureEdDSA signs the complete CertificateVerify content
/// directly. There is no pre-hash and no nonce-mode input: a null noise value
/// gives the deterministic RFC 8032 signature on every backend.
fn signEd25519(
    self: *const PrivateKey,
    msg: []const u8,
    out: []u8,
) SignError![]const u8 {
    if (comptime backend.active == .native) {
        return switch (self.key) {
            .ed25519_private => |*key_pair| signEd25519KeyPair(key_pair, msg, out),
            else => error.LibcryptoFailed,
        };
    } else {
        // Match the backend's outermost-wrapper error-queue contract on both
        // success and failure without nesting another guarded backend call.
        _ = ERR_set_mark();
        defer _ = ERR_pop_to_mark();
        var seed: [Ed25519.KeyPair.seed_length]u8 = undefined;
        defer secureZero(u8, &seed);
        var seed_len: usize = seed.len;
        if (EVP_PKEY_get_raw_private_key(self.key, &seed, &seed_len) != 1)
            return error.LibcryptoFailed;
        if (seed_len != seed.len) return error.LibcryptoFailed;
        var key_pair = Ed25519.KeyPair.generateDeterministic(seed) catch
            return error.LibcryptoFailed;
        defer secureZero(u8, mem.asBytes(&key_pair));
        return signEd25519KeyPair(&key_pair, msg, out);
    }
}

fn signEd25519KeyPair(
    key_pair: *const Ed25519.KeyPair,
    msg: []const u8,
    out: []u8,
) SignError![]const u8 {
    if (out.len < Ed25519.Signature.encoded_length) return error.BufferTooShort;
    const signature = key_pair.sign(msg, null) catch return error.LibcryptoFailed;
    out[0..Ed25519.Signature.encoded_length].* = signature.toBytes();
    return out[0..Ed25519.Signature.encoded_length];
}

// RFC 8446 §4.2.3 — RSA-PSS CertificateVerify uses the scheme hash for both
// the signature digest and MGF1, with salt length equal to the digest length.
test "PrivateKey.sign: RSA-PSS SHA-256 uses TLS parameters" {
    try skipNativeLoader();
    const rsa_pss_key_pem = @import("fixtures").rsa_pss_key_pem;
    var key: PrivateKey = try .fromPem(.rsa_pss_rsae_sha256, rsa_pss_key_pem);
    defer key.deinit();

    var sig: [256]u8 = undefined;
    const out = try key.sign("test message", &sig);
    try testing.expectEqual(@as(usize, 256), out.len);
}

// RFC 8446 §4.2.3 — RSA-PSS CertificateVerify signatures must fit the
// caller-provided output buffer or fail without truncation.
test "PrivateKey.sign: short RSA-PSS output buffer is rejected" {
    try skipNativeLoader();
    const rsa_pss_key_pem = @import("fixtures").rsa_pss_key_pem;
    var key: PrivateKey = try .fromPem(.rsa_pss_rsae_sha256, rsa_pss_key_pem);
    defer key.deinit();

    var sig: [1]u8 = undefined;
    try testing.expectError(error.BufferTooShort, key.sign("test message", &sig));
}

// RFC 8446 §4.4.3 — the CertificateVerify scheme must be compatible with the
// signing key; backend failures are not reported as output-buffer failures.
test "PrivateKey.sign: key and scheme mismatch is a libcrypto failure" {
    try skipNativeLoader();
    const scalar = @as([31]u8, @splat(0)) ++ .{1};
    var key: PrivateKey = try .fromP256Scalar(&scalar);
    defer key.deinit();
    key.scheme = .rsa_pss_rsae_sha256;

    var sig: [256]u8 = undefined;
    try testing.expectError(error.LibcryptoFailed, key.sign("test message", &sig));
}

// RFC 6979 §A.2.5 — the P-256/SHA-256 "sample" test vector. With
// deterministic nonces the signature is a pure function of key and message,
// so the DER bytes must match the published r/s exactly, on every run.
test "PrivateKey.sign: deterministic ECDSA matches the RFC 6979 vector" {
    var scalar: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(
        &scalar,
        "C9AFA9D845BA75166B5C215767B1D6934E50C3DB36E89B127B8A622B120F6721",
    );
    var key: PrivateKey = try .fromP256Scalar(&scalar);
    defer key.deinit();
    key.nonce_mode = .deterministic;

    // DER SEQUENCE of the vector's r and s; both have the high bit set, so
    // each carries a leading zero pad byte.
    var expected: [72]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, "3046" ++
        "022100" ++ "EFD48B2AACB6A8FD1140DD9CD45E81D69D2C877B56AAF991C34D0EA84EAF3716" ++
        "022100" ++ "F7CB1C942D657C41D436C7A1B6E29F65F3E900DBB9AFF4064DC4AB2F843ACDA8");

    var sig: [96]u8 = undefined;
    const out = try key.sign("sample", &sig);
    try testing.expectEqualSlices(u8, &expected, out);
    try testing.expectError(error.BufferTooShort, key.sign("sample", sig[0..1]));

    var again: [96]u8 = undefined;
    try testing.expectEqualSlices(u8, out, try key.sign("sample", &again));
}

// RFC 6979 §A.2.6 — the P-384/SHA-384 "sample" test vector, the second
// published known-answer for the deterministic-nonce option. Same contract
// as the A.2.5 test, on the 384-bit curve the TLS 1.3 ecdsa_secp384r1_sha384
// scheme signs with.
test "PrivateKey.sign: deterministic ECDSA P-384 matches the RFC 6979 A.2.6 vector" {
    var scalar: [48]u8 = undefined;
    _ = try std.fmt.hexToBytes(
        &scalar,
        "6B9D3DAD2E1B8C1C05B19875B6659F4DE23C3B667BF297BA9AA47740787137D8" ++
            "96D5724E4C70A825F872C9EA60D2EDF5",
    );
    // The P-384 ECDHE scalar loader produces the same EVP_PKEY the sign seam
    // consumes, so the fixture needs no new key-loading surface.
    var key: PrivateKey = .{
        .scheme = .ecdsa_secp384r1_sha384,
        .key = try backend.p384.privateKeyFromSecret(&scalar),
        .nonce_mode = .random,
    };
    defer key.deinit();
    key.nonce_mode = .deterministic;

    // DER SEQUENCE of the vector's r and s; both have the high bit set,
    // so each carries a leading zero pad byte.
    var expected: [104]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, "3066" ++
        "023100" ++ "94EDBB92A5ECB8AAD4736E56C691916B3F88140666CE9FA73D64C4EA95AD133C" ++
        "81A648152E44ACF96E36DD1E80FABE46" ++
        "023100" ++ "99EF4AEB15F178CEA1FE40DB2603138F130E740A19624526203B6351D0A3A94F" ++
        "A329C145786E679E7B82C71A38628AC8");

    var sig: [104]u8 = undefined;
    const out = try key.sign("sample", &sig);
    try testing.expectEqualSlices(u8, &expected, out);

    var again: [104]u8 = undefined;
    try testing.expectEqualSlices(u8, out, try key.sign("sample", &again));
}

// A scheme with no RFC 6979 to follow cannot honor the request — fail
// loudly, never fall back to a random nonce.
test "PrivateKey.sign: deterministic nonce with RSA-PSS is rejected" {
    try skipNativeLoader();
    const rsa_pss_key_pem = @import("fixtures").rsa_pss_key_pem;
    var key: PrivateKey = try .fromPem(.rsa_pss_rsae_sha256, rsa_pss_key_pem);
    defer key.deinit();
    key.nonce_mode = .deterministic;

    var sig: [256]u8 = undefined;
    try testing.expectError(
        error.DeterministicNonceUnsupported,
        key.sign("test message", &sig),
    );
}

// ---------------------------------------------------------------------------
// fromPemAuto — provider-backed scheme inference (#112)
// ---------------------------------------------------------------------------

// RFC 8446 §4.4.3 — the CertificateVerify signed content is the
// concatenation of 64×0x20, the role context string, one zero separator,
// and the transcript hash. Fixed bytes stand in for the hash: the sign seam
// is content-agnostic; the shape under test is the CertificateVerify layout.
fn certificateVerifyContent() [64 + "TLS 1.3, server CertificateVerify".len + 1 + 32]u8 {
    var content: [64 + "TLS 1.3, server CertificateVerify".len + 1 + 32]u8 = @splat(0x20);
    const context = "TLS 1.3, server CertificateVerify";
    @memcpy(content[64..][0..context.len], context);
    content[64 + context.len] = 0;
    @memset(content[64 + context.len + 1 ..], 0xa5);
    return content;
}

// RFC 8446 §4.2.3 — an rsaEncryption key maps to rsa_pss_rsae_sha256
// regardless of PEM container (libcrypto owns PKCS#8/PKCS#1 parsing), and
// the auto-inferred key signs a CertificateVerify-shaped content (#112).
test "PrivateKey.fromPemAuto: RSA PKCS#8 and PKCS#1 both infer rsa_pss_rsae_sha256" {
    try skipNativeLoader();
    const rsa_pkcs1_key_pem = @import("fixtures").rsa_pkcs1_key_pem;
    const rsa_pss_key_pem = @import("fixtures").rsa_pss_key_pem;
    var key: PrivateKey = try .fromPemAuto(rsa_pss_key_pem);
    defer key.deinit();
    try testing.expectEqual(SignatureScheme.rsa_pss_rsae_sha256, key.scheme);

    var pkcs1: PrivateKey = try .fromPemAuto(rsa_pkcs1_key_pem);
    defer pkcs1.deinit();
    try testing.expectEqual(SignatureScheme.rsa_pss_rsae_sha256, pkcs1.scheme);

    const content = certificateVerifyContent();
    var sig: [256]u8 = undefined;
    const out = try key.sign(&content, &sig);
    try testing.expectEqual(@as(usize, 256), out.len);
}

// RFC 8446 §4.2.3 — a prime256v1 key maps to ecdsa_secp256r1_sha256 and the
// auto-inferred key signs a CertificateVerify-shaped content (#112).
test "PrivateKey.fromPemAuto: P-256 infers ecdsa_secp256r1_sha256 and signs" {
    const ec_p256_key_pem = @import("fixtures").ec_p256_key_pem;
    var key: PrivateKey = try .fromPemAuto(ec_p256_key_pem);
    defer key.deinit();
    try testing.expectEqual(SignatureScheme.ecdsa_secp256r1_sha256, key.scheme);

    const content = certificateVerifyContent();
    var sig: [72]u8 = undefined;
    const out = try key.sign(&content, &sig);
    try testing.expect(out.len > 0);
}

// RFC 8446 §4.2.3 — a secp384r1 key maps to ecdsa_secp384r1_sha384 and the
// auto-inferred key signs a CertificateVerify-shaped content (#112).
test "PrivateKey.fromPemAuto: P-384 infers ecdsa_secp384r1_sha384 and signs" {
    const ec_p384_key_pem = @import("fixtures").ec_p384_key_pem;
    var key: PrivateKey = try .fromPemAuto(ec_p384_key_pem);
    defer key.deinit();
    try testing.expectEqual(SignatureScheme.ecdsa_secp384r1_sha384, key.scheme);

    const content = certificateVerifyContent();
    var sig: [104]u8 = undefined;
    const out = try key.sign(&content, &sig);
    try testing.expect(out.len > 0);
}

// RFC 8446 §4.2.3 — secp521r1 maps to ecdsa_secp521r1_sha512, but no backend
// advertises that scheme for CertificateVerify yet, so the capability gate
// rejects the key at load instead of letting it fail at the first
// CertificateVerify signature (#112).
test "PrivateKey.fromPemAuto: P-521 is rejected at load by the capability gate" {
    try skipNativeLoader();
    const ec_p521_key_pem = @import("fixtures").ec_p521_key_pem;
    var backend_key = try backend.sign.privateKeyFromPem(ec_p521_key_pem);
    defer backend.sign.freeKey(&backend_key);
    try testing.expectEqual(
        backend.SignatureAlgorithm.ecdsa_p521_sha512,
        try backend.sign.keyScheme(backend_key),
    );
    try testing.expectError(
        error.UnsupportedKeyScheme,
        PrivateKey.fromPemAuto(ec_p521_key_pem),
    );
}

fn Ed25519TestFixtures() type {
    // ziglint-ignore: Z028 — fixtures stay lazy for published library consumers.
    return @import("fixtures");
}

// RFC 8446 §4.2.3, §4.4.3 and RFC 8032 §5.1.6 — automatic PEM loading infers
// Ed25519, and signing is deterministic PureEdDSA over the exact content.
test "PrivateKey.fromPemAuto: Ed25519 pairs and signs CertificateVerify content" {
    if (capabilities.approved_only) return error.SkipZigTest;
    const fixtures = Ed25519TestFixtures();
    var key: PrivateKey = try .fromPemAuto(fixtures.ed25519_key_pem);
    defer key.deinit();
    try testing.expectEqual(SignatureScheme.ed25519, key.scheme);
    try key.pairsWith(&fixtures.ed25519_cert_der);

    const content = certificateVerifyContent();
    var signature: [Ed25519.Signature.encoded_length]u8 = undefined;
    const first = try key.sign(&content, &signature);
    var second_buf: [Ed25519.Signature.encoded_length]u8 = undefined;
    const second = try key.sign(&content, &second_buf);
    try testing.expectEqualSlices(u8, first, second);
    try testing.expectError(error.BufferTooShort, key.sign(&content, signature[0..63]));

    const key_pair = try Ed25519.KeyPair.generateDeterministic(fixtures.ed25519_seed);
    const parsed = Ed25519.Signature.fromBytes(first[0..Ed25519.Signature.encoded_length].*);
    try parsed.verify(&content, key_pair.public_key);
}

// RFC 8410 §7 — DER automatic loading and raw-seed construction reach the same
// Ed25519 key and CertificateVerify scheme as PEM automatic loading.
test "PrivateKey: Ed25519 DER and seed loaders match the PEM credential" {
    if (capabilities.approved_only) return error.SkipZigTest;
    const fixtures = Ed25519TestFixtures();
    var der_key: PrivateKey = try .fromDerAuto(&fixtures.native_ed25519_pkcs8_der);
    defer der_key.deinit();
    try testing.expectEqual(SignatureScheme.ed25519, der_key.scheme);
    try der_key.pairsWith(&fixtures.ed25519_cert_der);

    var seed_key: PrivateKey = try .fromEd25519Seed(&fixtures.ed25519_seed);
    defer seed_key.deinit();
    try testing.expectEqual(SignatureScheme.ed25519, seed_key.scheme);
    try seed_key.pairsWith(&fixtures.ed25519_cert_der);
}

// RFC 8446 §4.4.3 — CertificateVerify requires the leaf's exact private key;
// neither another Ed25519 key nor an ECDSA leaf pairs with this credential.
test "PrivateKey.pairsWith: Ed25519 rejects wrong-key and cross-algorithm leaves" {
    if (capabilities.approved_only) return error.SkipZigTest;
    const fixtures = Ed25519TestFixtures();
    var key: PrivateKey = try .fromPemAuto(fixtures.ed25519_key_pem);
    defer key.deinit();
    try testing.expectError(
        error.CertificateKeyMismatch,
        key.pairsWith(&fixtures.server_ecdsa_cert_der),
    );

    const other_seed: [Ed25519.KeyPair.seed_length]u8 = @splat(0x42);
    var other: PrivateKey = try .fromEd25519Seed(&other_seed);
    defer other.deinit();
    try testing.expectError(
        error.CertificateKeyMismatch,
        other.pairsWith(&fixtures.ed25519_cert_der),
    );
}

// RFC 8446 §4.2.3 — approved-only negotiation excludes Ed25519, so every
// automatic loader rejects the credential before a handshake can select it.
test "PrivateKey: approved-only rejects Ed25519 automatic loaders" {
    if (!capabilities.approved_only) return error.SkipZigTest;
    const fixtures = Ed25519TestFixtures();
    try testing.expectError(
        error.UnsupportedKeyScheme,
        PrivateKey.fromPemAuto(fixtures.ed25519_key_pem),
    );
    try testing.expectError(
        error.UnsupportedKeyScheme,
        PrivateKey.fromDerAuto(&fixtures.native_ed25519_pkcs8_der),
    );
    try testing.expectError(
        error.UnsupportedKeyScheme,
        PrivateKey.fromEd25519Seed(&fixtures.ed25519_seed),
    );
}

// RFC 8446 §4.2.3 defines ECDSA schemes only for secp256r1, secp384r1, and
// secp521r1: a secp224r1 key loads on every backend but has no scheme to
// map to — the deterministic loads-then-rejects vector for the mapping
// itself (#112).
test "PrivateKey.fromPemAuto: secp224r1 has no CertificateVerify scheme" {
    try skipNativeLoader();
    const ec_secp224r1_key_pem = @import("fixtures").ec_secp224r1_key_pem;
    try testing.expectError(
        error.UnsupportedKeyScheme,
        PrivateKey.fromPemAuto(ec_secp224r1_key_pem),
    );
}

// RFC 8446 §4.2.3 — inference cannot even begin: the PEM never loads, so
// the failure is the backend load error, not a scheme rejection (#112).
test "PrivateKey.fromPemAuto: garbage PEM fails at load" {
    try skipNativeLoader();
    try testing.expectError(error.LibcryptoFailed, PrivateKey.fromPemAuto("not a pem"));
}

// ---------------------------------------------------------------------------
// encrypted PEM — no password input path (#114)
// ---------------------------------------------------------------------------

// #114 — encrypted private keys are outside the loader contract. Both APIs
// must fail with the backend load error, never prompt on a terminal and never
// read process stdin, so an unattended startup cannot hang or consume input.
// The two containers libcrypto accepts are covered: PKCS#8 `ENCRYPTED PRIVATE
// KEY` (PBES2) and the legacy `Proc-Type: 4,ENCRYPTED` / `DEK-Info` headers.
// Non-interaction itself is proven by `zig build encrypted-pem-check` (pipe
// and PTY probes), which the test suite runs; this test pins the error.
test "PrivateKey.fromPem: encrypted PEM fails at load" {
    try skipNativeLoader();
    const encrypted_pkcs8_pem = @import("fixtures").rsa_pss_key_encrypted_pkcs8_pem;
    const encrypted_legacy_pem = @import("fixtures").rsa_pss_key_encrypted_legacy_pem;
    try testing.expectError(
        error.LibcryptoFailed,
        PrivateKey.fromPem(.rsa_pss_rsae_sha256, encrypted_pkcs8_pem),
    );
    try testing.expectError(
        error.LibcryptoFailed,
        PrivateKey.fromPem(.rsa_pss_rsae_sha256, encrypted_legacy_pem),
    );

    // The decline is scoped to password-protected input: the same key in
    // plaintext still loads through the identical call path.
    const rsa_pss_key_pem = @import("fixtures").rsa_pss_key_pem;
    var plaintext: PrivateKey = try .fromPem(.rsa_pss_rsae_sha256, rsa_pss_key_pem);
    plaintext.deinit();
}

// #114 — the automatic loader inherits the backend loader, so the decline
// must hold there too: encrypted input fails at load instead of falling
// through to scheme inference.
test "PrivateKey.fromPemAuto: encrypted PEM fails at load" {
    try skipNativeLoader();
    const encrypted_pkcs8_pem = @import("fixtures").rsa_pss_key_encrypted_pkcs8_pem;
    const encrypted_legacy_pem = @import("fixtures").rsa_pss_key_encrypted_legacy_pem;
    try testing.expectError(
        error.LibcryptoFailed,
        PrivateKey.fromPemAuto(encrypted_pkcs8_pem),
    );
    try testing.expectError(
        error.LibcryptoFailed,
        PrivateKey.fromPemAuto(encrypted_legacy_pem),
    );
}

// ---------------------------------------------------------------------------
// pairsWith — load-time cert/key pairing (#113)
// ---------------------------------------------------------------------------

// RFC 8446 §4.4.3 + §4.4.2 — the CertificateVerify key must be the private
// key of the leaf certificate (element [0] of the sender's chain): the
// fixture scalar and certificate are one credential (#113).
test "PrivateKey.pairsWith: P-256 scalar key pairs with its leaf certificate" {
    const server_ecdsa_cert_der = @import("fixtures").server_ecdsa_cert_der;
    const server_ecdsa_scalar = @import("fixtures").server_ecdsa_scalar;
    var key: PrivateKey = try .fromP256Scalar(&server_ecdsa_scalar);
    defer key.deinit();
    try key.pairsWith(&server_ecdsa_cert_der);
}

// RFC 8446 §4.4.3 — the startup shape #112/#113 enable together: an
// auto-inferred key whose pairing with its leaf is proven at load time.
test "PrivateKey.pairsWith: auto-inferred RSA and P-256 keys pair with their leaves" {
    try skipNativeLoader();
    const ec_p256_key_pem = @import("fixtures").ec_p256_key_pem;
    const rsa_pss_cert_der = @import("fixtures").rsa_pss_cert_der;
    const rsa_pss_key_pem = @import("fixtures").rsa_pss_key_pem;
    const server_cert_der = @import("fixtures").server_cert_der;
    var rsa: PrivateKey = try .fromPemAuto(rsa_pss_key_pem);
    defer rsa.deinit();
    try rsa.pairsWith(&rsa_pss_cert_der);

    var ec: PrivateKey = try .fromPemAuto(ec_p256_key_pem);
    defer ec.deinit();
    try ec.pairsWith(&server_cert_der);
}

// RFC 8446 §4.4.3 — a different key of the same algorithm does not pair;
// the named error distinguishes a rotation mismatch from a load failure
// (#113).
test "PrivateKey.pairsWith: same-algorithm mismatch is a named error" {
    const client_ecdsa_cert_der = @import("fixtures").client_ecdsa_cert_der;
    const server_ecdsa_scalar = @import("fixtures").server_ecdsa_scalar;
    var key: PrivateKey = try .fromP256Scalar(&server_ecdsa_scalar);
    defer key.deinit();
    try testing.expectError(
        error.CertificateKeyMismatch,
        key.pairsWith(&client_ecdsa_cert_der),
    );
}

// RFC 8446 §4.4.3 — an EC key never pairs with an RSA certificate; the
// cross-algorithm case cannot pass any curve or modulus comparison (#113).
test "PrivateKey.pairsWith: cross-algorithm mismatch is a named error" {
    const rsa_pss_cert_der = @import("fixtures").rsa_pss_cert_der;
    const server_ecdsa_scalar = @import("fixtures").server_ecdsa_scalar;
    var key: PrivateKey = try .fromP256Scalar(&server_ecdsa_scalar);
    defer key.deinit();
    try testing.expectError(
        error.CertificateKeyMismatch,
        key.pairsWith(&rsa_pss_cert_der),
    );
}

// #113 — an unparseable leaf is a distinct failure from a pairing mismatch,
// so rotation tooling can tell a corrupt file from a wrong key.
test "PrivateKey.pairsWith: garbage leaf DER is not a certificate" {
    const scalar = @as([31]u8, @splat(0)) ++ .{1};
    var key: PrivateKey = try .fromP256Scalar(&scalar);
    defer key.deinit();
    try testing.expectError(error.InvalidCertificate, key.pairsWith("garbage"));
}

// RFC 8446 §4.4.2 — one CertificateEntry contains exactly one DER
// certificate. A valid leaf followed by trailing bytes is not exact leaf DER
// and must remain distinct from a parsed-but-unpaired certificate (#113).
test "PrivateKey.pairsWith: trailing bytes make leaf DER invalid" {
    try skipNativeLoader();
    const rsa_pss_cert_der = @import("fixtures").rsa_pss_cert_der;
    const rsa_pss_key_pem = @import("fixtures").rsa_pss_key_pem;
    const leaf_with_trailing_byte = rsa_pss_cert_der ++ [_]u8{0};
    var key: PrivateKey = try .fromPemAuto(rsa_pss_key_pem);
    defer key.deinit();
    try testing.expectError(
        error.InvalidCertificate,
        key.pairsWith(&leaf_with_trailing_byte),
    );
}
