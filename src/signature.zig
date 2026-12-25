//! Signature helpers for TLS 1.3 CertificateVerify.

const std = @import("std");
const secureZero = std.crypto.secureZero;
const Ed25519 = std.crypto.sign.Ed25519;
const assert = std.debug.assert;
const mem = std.mem;
const testing = std.testing;

const backend = @import("crypto");
const mldsa = @import("crypto").mldsa;

const capabilities = @import("capabilities.zig");
const CertificateParser = @import("certificate_parser.zig");
const der = CertificateParser.der;
const memx = @import("memx.zig");
const signature_scheme = @import("signature_scheme.zig");
const SignatureScheme = signature_scheme.SignatureScheme;

pub const max_certificate_signature_schemes = signature_scheme.max_certificate_signature_schemes;
pub const OfferedCertificateSchemes = signature_scheme.OfferedCertificateSchemes;

/// The libcrypto loader keeps its provider error spellings. Loader tests that
/// assert those spellings branch on the active backend; the crypto repo owns
/// the native loader's own error taxonomy (#249).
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
    InvalidPassword,
    InvalidPrivateKey,
    PemLabelMismatch,
    PrivateKeyTooLarge,
    PublicKeyMismatch,
    RsaMultiPrimeUnsupported,
    RsaPssParametersUnsupported,
    UnsupportedModulusLength,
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
    .ecdsa_secp521r1_sha512,
    .rsa_pss_rsae_sha256,
    .rsa_pss_rsae_sha384,
    .rsa_pss_rsae_sha512,
    .ed25519,
    .mldsa44,
    .mldsa65,
    .mldsa87,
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

    /// Capture an in-memory slice of SignatureScheme values.
    pub fn captureSchemes(
        self: *OfferedSchemes,
        schemes: []const SignatureScheme,
    ) void {
        self.clear();
        for (schemes) |scheme| self.insert(scheme);
    }

    pub fn insert(self: *OfferedSchemes, scheme: SignatureScheme) void {
        const index = schemeIndex(scheme) orelse return;
        self.set.set(index);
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

    // RFC 8446 §4.2.3 — in-memory scheme lists populate the same 2-byte mask.
    var listed: OfferedSchemes = .empty;
    listed.captureSchemes(&.{ .rsa_pss_rsae_sha512, .ed25519 });
    try testing.expect(listed.contains(.rsa_pss_rsae_sha512));
    try testing.expect(listed.contains(.ed25519));
    try testing.expect(!listed.contains(.ecdsa_secp256r1_sha256));
    listed.insert(.ecdsa_secp256r1_sha256);
    try testing.expect(listed.contains(.ecdsa_secp256r1_sha256));
    try testing.expectEqual(@as(usize, 2), @sizeOf(OfferedSchemes));
}

/// The largest CertificateVerify signature any scheme produces, for callers
/// that size a signing buffer.
pub const max_certificate_verify_signature_len =
    mldsa.ParameterSet.max_signature_len;

/// FIPS 204 private seed as it appears inside a seed-only PKCS#8.
pub const MldsaKey = struct {
    set: mldsa.ParameterSet,
    seed: [mldsa.seed_len]u8,
};

fn mldsaSetOfScheme(scheme: SignatureScheme) ?mldsa.ParameterSet {
    return switch (scheme) {
        .mldsa44 => .mldsa44,
        .mldsa65 => .mldsa65,
        .mldsa87 => .mldsa87,
        else => null,
    };
}

fn mldsaSchemeOfSet(set: mldsa.ParameterSet) SignatureScheme {
    return switch (set) {
        .mldsa44 => .mldsa44,
        .mldsa65 => .mldsa65,
        .mldsa87 => .mldsa87,
    };
}

const pkcs8_pem_begin = "-----BEGIN PRIVATE KEY-----";
const pkcs8_pem_end = "-----END PRIVATE KEY-----";
const pkcs8_pem_decoder = std.base64.standard.decoderWithIgnore("\t\n\x0b\x0c\r ");

/// Decode a PKCS#8 PEM body into caller storage. Null when the armor or the
/// base64 does not fit the shape; the caller then falls back to the backend,
/// which owns its own error taxonomy.
fn decodePkcs8Pem(pem: []const u8, out: []u8) ?[]const u8 {
    const begin = mem.find(u8, pem, pkcs8_pem_begin) orelse return null;
    const body_start = begin + pkcs8_pem_begin.len;
    const end = mem.find(u8, pem[body_start..], pkcs8_pem_end) orelse return null;
    const len = pkcs8_pem_decoder.decode(out, pem[body_start..][0..end]) catch return null;
    return out[0..len];
}

fn isUniversal(
    element: der.Element,
    tag: der.Tag,
    pc: der.PC,
) bool {
    return element.identifier.class == .universal and
        element.identifier.tag == tag and
        element.identifier.pc == pc;
}

/// RFC 9881 §2, FIPS 204 §3.2 — return the ML-DSA set when `bytes` is a
/// PKCS#8 PrivateKeyInfo naming one, else null. Never errors: a non-PKCS#8
/// input (SEC1, PKCS#1) is simply not ML-DSA and falls through to the backend.
fn sniffMldsaPkcs8(bytes: []const u8) ?mldsa.ParameterSet {
    const outer = der.Element.parse(bytes, 0) catch return null;
    if (!isUniversal(outer, .sequence, .constructed) or outer.slice.end != bytes.len)
        return null;
    const version = der.Element.parse(bytes, outer.slice.start) catch return null;
    if (!isUniversal(version, .integer, .primitive) or
        version.slice.end > outer.slice.end)
        return null;
    const alg = der.Element.parse(bytes, version.slice.end) catch return null;
    if (!isUniversal(alg, .sequence, .constructed) or alg.slice.end > outer.slice.end)
        return null;
    const oid = der.Element.parse(bytes, alg.slice.start) catch return null;
    if (!isUniversal(oid, .object_identifier, .primitive) or
        oid.slice.end != alg.slice.end)
        return null;
    const algorithm = CertificateParser.Algorithm.map.get(
        bytes[oid.slice.start..oid.slice.end],
    ) orelse return null;
    return switch (algorithm) {
        .ml_dsa_44 => .mldsa44,
        .ml_dsa_65 => .mldsa65,
        .ml_dsa_87 => .mldsa87,
        else => null,
    };
}

/// RFC 9881 §2, FIPS 204 §3.2 — parse a seed-only PKCS#8 for `expected`.
/// Only the seed CHOICE is accepted: an expanded or both-form key is a
/// different encoding and is refused rather than re-derived.
fn parseMldsaPkcs8(bytes: []const u8, expected: mldsa.ParameterSet) ExplicitLoadError!MldsaKey {
    const set = sniffMldsaPkcs8(bytes) orelse return error.InvalidEncoding;
    if (set != expected) return error.InvalidEncoding;
    const outer = der.Element.parse(bytes, 0) catch return error.InvalidEncoding;
    if (!isUniversal(outer, .sequence, .constructed) or outer.slice.end != bytes.len)
        return error.InvalidEncoding;
    const version = der.Element.parse(bytes, outer.slice.start) catch
        return error.InvalidEncoding;
    // X.509-adjacent PKCS#8 uses version 0 (RFC 5958 §2); anything else is a
    // different structure, not another spelling of this one.
    if (!isUniversal(version, .integer, .primitive) or
        version.slice.end > outer.slice.end or
        version.slice.end - version.slice.start != 1 or
        bytes[version.slice.start] != 0)
        return error.InvalidEncoding;
    const alg = der.Element.parse(bytes, version.slice.end) catch
        return error.InvalidEncoding;
    if (!isUniversal(alg, .sequence, .constructed) or alg.slice.end > outer.slice.end)
        return error.InvalidEncoding;
    const oid = der.Element.parse(bytes, alg.slice.start) catch
        return error.InvalidEncoding;
    if (!isUniversal(oid, .object_identifier, .primitive) or
        oid.slice.end != alg.slice.end)
        return error.InvalidEncoding;
    const private_key = der.Element.parse(bytes, alg.slice.end) catch
        return error.InvalidEncoding;
    if (!isUniversal(private_key, .octetstring, .primitive) or
        private_key.slice.end != outer.slice.end)
        return error.InvalidEncoding;
    const inner = der.Element.parse(bytes, private_key.slice.start) catch
        return error.InvalidEncoding;
    if (inner.identifier.class != .context_specific or
        inner.identifier.pc != .primitive or
        @backingInt(inner.identifier.tag) != 0 or
        inner.slice.end - inner.slice.start != mldsa.seed_len or
        inner.slice.end != private_key.slice.end)
        return error.InvalidEncoding;
    var key: MldsaKey = .{ .set = set, .seed = undefined };
    @memcpy(&key.seed, bytes[inner.slice.start..inner.slice.end]);
    return key;
}

/// Derive the public key from a seed with std, which is pure key expansion on
/// every backend; it is used by `pairsWith`, never to verify a peer.
fn deriveMldsaPublicKey(
    key: *const MldsaKey,
    out: *[mldsa.ParameterSet.max_public_key_len]u8,
) []const u8 {
    return switch (key.set) {
        inline .mldsa44, .mldsa65, .mldsa87 => |set| blk: {
            const M = switch (set) {
                .mldsa44 => std.crypto.sign.mldsa.MLDSA44,
                .mldsa65 => std.crypto.sign.mldsa.MLDSA65,
                .mldsa87 => std.crypto.sign.mldsa.MLDSA87,
            };
            // The expanded key embeds the secret vectors; wipe the expansion.
            var key_pair = M.newKeyFromSeed(&key.seed);
            defer secureZero(u8, mem.asBytes(&key_pair));
            const bytes = key_pair.pk.toBytes();
            @memcpy(out[0..bytes.len], &bytes);
            break :blk out[0..bytes.len];
        },
    };
}

pub const PrivateKey = struct {
    scheme: SignatureScheme,
    key: Key,
    /// RFC 6979 nonce strategy (baskingspot/tls#82): `.deterministic`
    /// makes identical ECDSA key and message yield identical signature bytes
    /// for byte-reproducible seeded transcripts on every backend. RSA-PSS
    /// rejects that mode rather than silently signing with a random nonce.
    /// Ed25519 is deterministic PureEdDSA under RFC 8032 in either mode.
    nonce_mode: NonceMode,

    /// ML-DSA lives as a FIPS 204 seed: the provider seam is stateless, and
    /// the backend cannot name an ML-DSA key through its scheme inference.
    /// tls owns the PKCS#8 parse; the backend only ever sees the seed.
    const Key = union(enum) {
        provider: backend.sign.pkey,
        mldsa: MldsaKey,
    };

    pub fn fromDer(scheme: SignatureScheme, der_bytes: []const u8) ExplicitLoadError!PrivateKey {
        if (mldsaSetOfScheme(scheme)) |set| {
            if (!mldsa.supportsSign(set)) return error.UnsupportedSignatureScheme;
            return .{
                .scheme = scheme,
                .key = .{ .mldsa = try parseMldsaPkcs8(der_bytes, set) },
                .nonce_mode = .random,
            };
        }
        const key = backend.sign.privateKeyFromDer(der_bytes) catch |err| {
            if (comptime backend.active == .native) {
                if (err == error.SigningFailed) return error.LibcryptoFailed;
            }
            if (err == error.UnsupportedSignatureAlgorithm)
                return error.UnsupportedSignatureScheme;
            return @errorCast(err);
        };
        return .{ .scheme = scheme, .key = .{ .provider = key }, .nonce_mode = .random };
    }

    pub fn fromPem(scheme: SignatureScheme, pem: []const u8) ExplicitLoadError!PrivateKey {
        if (mldsaSetOfScheme(scheme) != null) {
            var buf: [8192]u8 = undefined;
            defer secureZero(u8, &buf);
            const der_bytes = decodePkcs8Pem(pem, &buf) orelse
                return error.InvalidEncoding;
            return fromDer(scheme, der_bytes);
        }
        const key = backend.sign.privateKeyFromPem(pem) catch |err| {
            if (comptime backend.active == .native) {
                if (err == error.SigningFailed) return error.LibcryptoFailed;
            }
            if (err == error.UnsupportedSignatureAlgorithm)
                return error.UnsupportedSignatureScheme;
            return @errorCast(err);
        };
        return .{ .scheme = scheme, .key = .{ .provider = key }, .nonce_mode = .random };
    }

    /// RFC 8446 §4.2.3 — infer the CertificateVerify scheme from the loaded
    /// key (#112). The explicit `fromPem` stays caller-pins-scheme; this
    /// path derives the scheme from the key's exact type and curve, then
    /// gates it against the active backend's advertised CertificateVerify
    /// schemes. The backend loader accepts RSA 2048-4096, P-256/P-384, and
    /// Ed25519, and P-521 where the compiled fastp engine backs it; any other
    /// key fails at load (`InvalidEncoding` on libcrypto, the native loader's
    /// own error on native), and a loaded key the active backend cannot sign
    /// fails here with `error.UnsupportedKeyScheme`.
    pub fn fromPemAuto(pem: []const u8) LoadError!PrivateKey {
        var buf: [8192]u8 = undefined;
        defer secureZero(u8, &buf);
        if (decodePkcs8Pem(pem, &buf)) |der_bytes| {
            if (sniffMldsaPkcs8(der_bytes)) |set| {
                if (!mldsa.supportsSign(set)) return error.UnsupportedKeyScheme;
                const key = parseMldsaPkcs8(der_bytes, set) catch
                    return error.InvalidEncoding;
                return .{
                    .scheme = mldsaSchemeOfSet(set),
                    .key = .{ .mldsa = key },
                    .nonce_mode = .random,
                };
            }
        }
        var key = backend.sign.privateKeyFromPem(pem) catch |err| {
            if (comptime backend.active == .native) {
                if (err == error.SigningFailed) return error.LibcryptoFailed;
            }
            if (err == error.UnsupportedSignatureAlgorithm)
                return error.UnsupportedSignatureScheme;
            return @errorCast(err);
        };
        // Two fallible steps: a scheme-rejected key must not leak the
        // loaded EVP_PKEY.
        errdefer backend.sign.freeKey(&key);
        const scheme = fromProvider(try backend.sign.keyScheme(&key));
        if (!capabilities.supportsCertificateVerifyScheme(scheme))
            return error.UnsupportedKeyScheme;
        return .{ .scheme = scheme, .key = .{ .provider = key }, .nonce_mode = .random };
    }

    /// RFC 8446 §4.2.3 — DER counterpart to `fromPemAuto`. The backend owns
    /// PKCS#8/SEC1 parsing; this layer owns scheme inference and policy.
    pub fn fromDerAuto(der_bytes: []const u8) LoadError!PrivateKey {
        if (sniffMldsaPkcs8(der_bytes)) |set| {
            if (!mldsa.supportsSign(set)) return error.UnsupportedKeyScheme;
            const mldsa_key = parseMldsaPkcs8(der_bytes, set) catch
                return error.InvalidEncoding;
            return .{
                .scheme = mldsaSchemeOfSet(set),
                .key = .{ .mldsa = mldsa_key },
                .nonce_mode = .random,
            };
        }
        var key = backend.sign.privateKeyFromDer(der_bytes) catch |err| {
            if (comptime backend.active == .native) {
                if (err == error.SigningFailed) return error.LibcryptoFailed;
            }
            if (err == error.UnsupportedSignatureAlgorithm)
                return error.UnsupportedSignatureScheme;
            return @errorCast(err);
        };
        errdefer backend.sign.freeKey(&key);
        const scheme = fromProvider(try backend.sign.keyScheme(&key));
        if (!capabilities.supportsCertificateVerifyScheme(scheme))
            return error.UnsupportedKeyScheme;
        return .{ .scheme = scheme, .key = .{ .provider = key }, .nonce_mode = .random };
    }

    /// RFC 8410 §7 — wrap a 32-byte Ed25519 seed in its PKCS#8 PrivateKeyInfo
    /// encoding so every backend uses the same validated key-loading path.
    pub fn fromEd25519Seed(seed: *const [Ed25519.KeyPair.seed_length]u8) LoadError!PrivateKey {
        const prefix = [_]u8{
            0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06,
            0x03, 0x2b, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20,
        };
        var encoded: [prefix.len + Ed25519.KeyPair.seed_length]u8 = prefix ++ seed.*;
        defer secureZero(u8, &encoded);
        return fromDerAuto(&encoded);
    }

    pub fn fromP256Scalar(scalar: *const [32]u8) ScalarKeyError!PrivateKey {
        const key = backend.sign.privateKeyFromP256Scalar(scalar) catch |err| {
            if (comptime backend.active == .native) {
                if (err == error.SigningFailed) return error.LibcryptoFailed;
            }
            if (err == error.UnsupportedSignatureAlgorithm)
                return error.UnsupportedSignatureScheme;
            return @errorCast(err);
        };
        return .{
            .scheme = .ecdsa_secp256r1_sha256,
            .key = .{ .provider = key },
            .nonce_mode = .random,
        };
    }

    pub fn deinit(self: *PrivateKey) void {
        switch (self.key) {
            // Native wipes its inline key pair; libcrypto releases its provider key.
            .provider => |*key| backend.sign.freeKey(key),
            .mldsa => |*key| secureZero(u8, &key.seed),
        }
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
        if (self.key == .mldsa) {
            const key = &self.key.mldsa;
            if (self.scheme != mldsaSchemeOfSet(key.set))
                return error.UnsupportedSignatureScheme;
            // Every ML-DSA backend hedges; a caller that needs reproducible
            // bytes cannot get them from this scheme.
            if (self.nonce_mode == .deterministic)
                return error.DeterministicNonceUnsupported;
            return mldsa.sign(key.set, &key.seed, msg, out) catch |err| switch (err) {
                // `sign` passes the empty context and cannot exceed the 255-byte bound.
                error.ContextTooLong => unreachable,
                error.BufferTooShort => error.BufferTooShort,
                error.LibcryptoFailed => error.LibcryptoFailed,
            };
        }
        if (self.scheme == .ed25519) return signEd25519(self, msg, out);
        // RFC 8017 §9.1 — RSA-PSS draws a random salt. The deterministic mode
        // is an ECDSA-only request; refuse it here so every backend agrees.
        switch (self.scheme) {
            .rsa_pss_rsae_sha256,
            .rsa_pss_rsae_sha384,
            .rsa_pss_rsae_sha512,
            => if (self.nonce_mode == .deterministic)
                return error.DeterministicNonceUnsupported,
            else => {},
        }
        const scheme = try toProvider(self.scheme);
        return backend.sign.sign(
            &self.key.provider,
            scheme,
            msg,
            out,
            self.nonce_mode,
        ) catch |err| {
            if (comptime backend.active == .native) {
                if (err == error.SigningFailed) return error.LibcryptoFailed;
            }
            return switch (err) {
                error.UnsupportedSignatureAlgorithm => error.UnsupportedSignatureScheme,
                else => @errorCast(err),
            };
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
        if (self.key == .mldsa) {
            const key = &self.key.mldsa;
            // The contract says exactly one certificate. The certificate
            // parser accepts trailing bytes, so check the envelope here.
            const outer = der.Element.parse(leaf_cert_der, 0) catch
                return error.InvalidCertificate;
            if (!isUniversal(outer, .sequence, .constructed) or
                outer.slice.end != leaf_cert_der.len)
                return error.InvalidCertificate;
            const parsed = CertificateParser.parse(.{
                .buffer = leaf_cert_der,
                .index = 0,
            }) catch return error.InvalidCertificate;
            const expected_key: CertificateParser.Parsed.PubKeyAlgo = switch (key.set) {
                .mldsa44 => .ml_dsa_44,
                .mldsa65 => .ml_dsa_65,
                .mldsa87 => .ml_dsa_87,
            };
            if (std.meta.activeTag(parsed.pub_key_algo) != std.meta.activeTag(expected_key))
                return error.CertificateKeyMismatch;
            var storage: [mldsa.ParameterSet.max_public_key_len]u8 = undefined;
            const derived = deriveMldsaPublicKey(key, &storage);
            if (!mem.eql(u8, derived, parsed.pubKey())) return error.CertificateKeyMismatch;
            return;
        }
        const paired = backend.sign.privateKeyPairsWithCertificate(
            &self.key.provider,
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
        return switch (self.key.provider) {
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
        if (EVP_PKEY_get_raw_private_key(self.key.provider, &seed, &seed_len) != 1)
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

// Fixture imports stay in functions so the published tarball never needs the
// fixtures module (#66).
fn fixtureMldsaLeafKeyPem() []const u8 {
    // ziglint-ignore: Z028
    return @import("fixtures").mldsa65_leaf_key_pem;
}
fn fixtureMldsaLeafDer() []const u8 {
    // ziglint-ignore: Z028
    return &@import("fixtures").mldsa65_leaf_mldsa_der;
}
fn fixtureMldsa87RootDer() []const u8 {
    // ziglint-ignore: Z028
    return &@import("fixtures").mldsa87_root_der;
}

// RFC 9881 §2, draft-ietf-tls-mldsa-06 §3.2 — an ML-DSA PKCS#8 carries the
// FIPS 204 seed; tls parses it and signs through the stateless provider seam.
// The produced signature verifies against the leaf's public key, and
// pairsWith derives the same key.
test "PrivateKey.fromPemAuto: ML-DSA-65 seed signs and pairs with its leaf" {
    var key: PrivateKey = try .fromPemAuto(fixtureMldsaLeafKeyPem());
    defer key.deinit();
    try testing.expectEqual(SignatureScheme.mldsa65, key.scheme);

    try key.pairsWith(fixtureMldsaLeafDer());
    try testing.expectError(
        error.CertificateKeyMismatch,
        key.pairsWith(fixtureMldsa87RootDer()),
    );

    var out: [max_certificate_verify_signature_len]u8 = undefined;
    const message = "baskingspot/tls ML-DSA signing unit test";
    const sig = try key.sign(message, &out);
    try testing.expectEqual(@as(usize, 3309), sig.len);

    const leaf = try CertificateParser.parse(.{
        .buffer = fixtureMldsaLeafDer(),
        .index = 0,
    });
    try mldsa.verify(.mldsa65, leaf.pubKey(), message, sig);

    var tampered: [max_certificate_verify_signature_len]u8 = undefined;
    @memcpy(tampered[0..sig.len], sig);
    tampered[0] ^= 1;
    try testing.expectError(
        error.SignatureVerificationFailed,
        mldsa.verify(.mldsa65, leaf.pubKey(), message, tampered[0..sig.len]),
    );

    // The signed length is exact: one byte short is refused before signing.
    var short: [3308]u8 = undefined;
    try testing.expectError(error.BufferTooShort, key.sign(message, &short));
}

// FIPS 204 §3.2, RFC 9881 §2 — only the seed CHOICE of PKCS#8 is accepted,
// and the envelope must be the structure it claims: version 0, universal
// constructed SEQUENCE, absent AlgorithmIdentifier parameters, and an
// [0] primitive OCTET STRING of exactly 32 bytes that ends the privateKey.
test "PrivateKey.fromDer: ML-DSA PKCS#8 negatives" {
    var buf: [256]u8 = undefined;
    const valid = decodePkcs8Pem(fixtureMldsaLeafKeyPem(), &buf) orelse
        return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 54), valid.len);
    var key: PrivateKey = try .fromDer(.mldsa65, valid);
    key.deinit();

    var copy: [54]u8 = undefined;

    // Version 2 is a different structure.
    @memcpy(&copy, valid);
    copy[4] = 2;
    try testing.expectError(error.InvalidEncoding, PrivateKey.fromDer(.mldsa65, &copy));

    // A primitive SEQUENCE is not DER.
    @memcpy(&copy, valid);
    copy[0] = 0x10;
    try testing.expectError(error.InvalidEncoding, PrivateKey.fromDer(.mldsa65, &copy));

    // Truncated after the seed.
    try testing.expectError(
        error.InvalidEncoding,
        PrivateKey.fromDer(.mldsa65, valid[0 .. valid.len - 1]),
    );

    // A 31-byte seed.
    @memcpy(&copy, valid);
    copy[21] = 31;
    try testing.expectError(error.InvalidEncoding, PrivateKey.fromDer(.mldsa65, &copy));

    // The expanded-key OCTET STRING form.
    @memcpy(&copy, valid);
    copy[20] = 0x04;
    try testing.expectError(error.InvalidEncoding, PrivateKey.fromDer(.mldsa65, &copy));

    // The both-form SEQUENCE.
    @memcpy(&copy, valid);
    copy[20] = 0x30;
    try testing.expectError(error.InvalidEncoding, PrivateKey.fromDer(.mldsa65, &copy));

    // AlgorithmIdentifier parameters (NULL) after the OID.
    const with_params = [_]u8{
        0x30, 0x36, 0x02, 0x01, 0x00, 0x30, 0x0d, 0x06,
        0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04,
        0x03, 0x12, 0x05, 0x00, 0x04, 0x22, 0x80, 0x20,
    } ++ valid[22..54].*;
    try testing.expectError(
        error.InvalidEncoding,
        PrivateKey.fromDer(.mldsa65, &with_params),
    );
}

// RFC 8446 §4.2.3 — a caller that asks for deterministic nonces with ML-DSA
// gets an error, not a hedged signature that silently is not reproducible.
test "PrivateKey.sign: ML-DSA rejects deterministic nonces" {
    var key: PrivateKey = try .fromPem(.mldsa65, fixtureMldsaLeafKeyPem());
    defer key.deinit();
    key.nonce_mode = .deterministic;
    var out: [max_certificate_verify_signature_len]u8 = undefined;
    try testing.expectError(
        error.DeterministicNonceUnsupported,
        key.sign("deterministic", &out),
    );
}

// RFC 8446 §4.4.3 — the pairsWith contract is exactly one certificate; the
// certificate parser itself accepts trailing bytes, so the ML-DSA path checks
// the envelope.
test "PrivateKey.pairsWith: ML-DSA rejects trailing certificate bytes" {
    var key: PrivateKey = try .fromPem(.mldsa65, fixtureMldsaLeafKeyPem());
    defer key.deinit();
    try key.pairsWith(fixtureMldsaLeafDer());
    var padded: [fixtureMldsaLeafDer().len + 1]u8 = undefined;
    @memcpy(padded[0..fixtureMldsaLeafDer().len], fixtureMldsaLeafDer());
    padded[fixtureMldsaLeafDer().len] = 0;
    try testing.expectError(error.InvalidCertificate, key.pairsWith(&padded));
}

// RFC 9881 §2 — the explicit loader pins the set and rejects a PKCS#8 whose
// OID names a different one.
test "PrivateKey.fromPem: ML-DSA set pin rejects another set" {
    try testing.expectError(
        error.InvalidEncoding,
        PrivateKey.fromPem(.mldsa44, fixtureMldsaLeafKeyPem()),
    );
    var key: PrivateKey = try .fromPem(.mldsa65, fixtureMldsaLeafKeyPem());
    key.deinit();
}

// RFC 8446 §4.2.3 — RSA-PSS CertificateVerify uses the scheme hash for both
// the signature digest and MGF1, with salt length equal to the digest length.
test "PrivateKey.sign: RSA-PSS SHA-256 uses TLS parameters" {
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
    const rsa_pss_key_pem = @import("fixtures").rsa_pss_key_pem;
    var key: PrivateKey = try .fromPem(.rsa_pss_rsae_sha256, rsa_pss_key_pem);
    defer key.deinit();

    var sig: [1]u8 = undefined;
    try testing.expectError(error.BufferTooShort, key.sign("test message", &sig));
}

// RFC 8446 §4.4.3 — the CertificateVerify scheme must be compatible with the
// signing key; backend failures are not reported as output-buffer failures.
test "PrivateKey.sign: key and scheme mismatch is a backend failure" {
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
        .key = .{ .provider = try backend.p384.privateKeyFromSecret(&scalar) },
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
// regardless of PEM container (each loader owns PKCS#8/PKCS#1 parsing), and
// the auto-inferred key signs a CertificateVerify-shaped content (#112).
test "PrivateKey.fromPemAuto: RSA PKCS#8 and PKCS#1 both infer rsa_pss_rsae_sha256" {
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

// RFC 8446 §4.2.3 — secp521r1 maps to ecdsa_secp521r1_sha512. Where the
// compiled fastp engine backs P-521, the loader infers the scheme and signs;
// elsewhere the key fails at load on native or at the scheme capability gate
// on libcrypto (#112, #237).
test "PrivateKey.fromPemAuto: P-521 follows the backend capability" {
    const ec_p521_key_pem = @import("fixtures").ec_p521_key_pem;
    if (comptime capabilities.supportsCertificateVerifyScheme(.ecdsa_secp521r1_sha512)) {
        var key: PrivateKey = try .fromPemAuto(ec_p521_key_pem);
        defer key.deinit();
        try testing.expectEqual(SignatureScheme.ecdsa_secp521r1_sha512, key.scheme);

        const content = certificateVerifyContent();
        var sig: [141]u8 = undefined;
        const out = try key.sign(&content, &sig);
        try testing.expect(out.len > 0);
    } else if (comptime capabilities.active_backend == .native) {
        try testing.expectError(
            error.UnsupportedCurve,
            PrivateKey.fromPemAuto(ec_p521_key_pem),
        );
    } else {
        try testing.expectError(
            error.UnsupportedKeyScheme,
            PrivateKey.fromPemAuto(ec_p521_key_pem),
        );
    }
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

// RFC 8446 §4.2.3 — secp224r1 has no ECDSA CertificateVerify scheme, and the
// backend key loader rejects the curve at load with InvalidEncoding (#112).
test "PrivateKey.fromPemAuto: secp224r1 is rejected at load by the backend key policy" {
    const ec_secp224r1_key_pem = @import("fixtures").ec_secp224r1_key_pem;
    if (comptime capabilities.active_backend == .native) {
        try testing.expectError(
            error.UnsupportedCurve,
            PrivateKey.fromPemAuto(ec_secp224r1_key_pem),
        );
    } else {
        try testing.expectError(
            error.InvalidEncoding,
            PrivateKey.fromPemAuto(ec_secp224r1_key_pem),
        );
    }
}

// RFC 8446 §4.2.3 — inference cannot even begin: the PEM never loads, so
// the failure is the backend load error, not a scheme rejection (#112).
test "PrivateKey.fromPemAuto: garbage PEM fails at load" {
    if (comptime capabilities.active_backend == .native) {
        try testing.expectError(error.InvalidPemEncoding, PrivateKey.fromPemAuto("not a pem"));
    } else {
        try testing.expectError(error.LibcryptoFailed, PrivateKey.fromPemAuto("not a pem"));
    }
}

// ---------------------------------------------------------------------------
// encrypted PEM — no password input path (#114)
// ---------------------------------------------------------------------------

// #114 — encrypted private keys are outside the loader contract. Both APIs
// must fail with the backend load error, never prompt on a terminal and never
// read process stdin, so an unattended startup cannot hang or consume input.
// The two containers both loaders recognize are covered: PKCS#8 `ENCRYPTED
// PRIVATE KEY` (PBES2) and the legacy `Proc-Type: 4,ENCRYPTED` / `DEK-Info`
// headers. Non-interaction itself is proven by `zig build encrypted-pem-check`
// (pipe and PTY probes), which the libcrypto test suite runs; this test pins
// each lane's error.
test "PrivateKey.fromPem: encrypted PEM fails at load" {
    const encrypted_pkcs8_pem = @import("fixtures").rsa_pss_key_encrypted_pkcs8_pem;
    const encrypted_legacy_pem = @import("fixtures").rsa_pss_key_encrypted_legacy_pem;
    if (comptime capabilities.active_backend == .native) {
        try testing.expectError(
            error.EncryptedPrivateKeyUnsupported,
            PrivateKey.fromPem(.rsa_pss_rsae_sha256, encrypted_pkcs8_pem),
        );
        try testing.expectError(
            error.EncryptedPrivateKeyUnsupported,
            PrivateKey.fromPem(.rsa_pss_rsae_sha256, encrypted_legacy_pem),
        );
    } else {
        try testing.expectError(
            error.LibcryptoFailed,
            PrivateKey.fromPem(.rsa_pss_rsae_sha256, encrypted_pkcs8_pem),
        );
        try testing.expectError(
            error.LibcryptoFailed,
            PrivateKey.fromPem(.rsa_pss_rsae_sha256, encrypted_legacy_pem),
        );
    }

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
    const encrypted_pkcs8_pem = @import("fixtures").rsa_pss_key_encrypted_pkcs8_pem;
    const encrypted_legacy_pem = @import("fixtures").rsa_pss_key_encrypted_legacy_pem;
    if (comptime capabilities.active_backend == .native) {
        try testing.expectError(
            error.EncryptedPrivateKeyUnsupported,
            PrivateKey.fromPemAuto(encrypted_pkcs8_pem),
        );
        try testing.expectError(
            error.EncryptedPrivateKeyUnsupported,
            PrivateKey.fromPemAuto(encrypted_legacy_pem),
        );
    } else {
        try testing.expectError(
            error.LibcryptoFailed,
            PrivateKey.fromPemAuto(encrypted_pkcs8_pem),
        );
        try testing.expectError(
            error.LibcryptoFailed,
            PrivateKey.fromPemAuto(encrypted_legacy_pem),
        );
    }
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
