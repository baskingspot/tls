//! X.509 policy checks used by TLS Certificate parsing.
//!
//! RFC 8446 §4.4.2.2

const std = @import("std");
const mem = std.mem;
const testing = std.testing;

const capabilities = @import("capabilities.zig");
const Certificate = @import("certificate_parser.zig");
const fuzz_compat = @import("fuzz_compat.zig");
const SignatureScheme = @import("signature_scheme.zig").SignatureScheme;

pub const PolicyError = error{
    CertificateLeafPolicyRejected,
    UnsupportedCertificateVersion,
    CertificateKeyUsageRejected,
    CertificateExtendedKeyUsageRejected,
    CertificateSignatureAlgorithmRejected,
    CertificateIssuerNotCa,
    /// RFC 5280 §4.2.1.9 — a non-self-issued intermediate CA certificate
    /// follows an issuer whose pathLenConstraint does not allow it.
    CertificatePathLengthExceeded,
};

pub const LeafUsage = enum {
    none,
    server_auth,
    /// Client-auth leaf policy: EKU clientAuth and KeyUsage.digitalSignature
    /// enforced when present, plus X.509v3 and signature-algorithm checks.
    client_auth,
};

/// The way a peer leaf certificate becomes an authenticated identity.
pub const IdentityPolicy = enum {
    /// Build a certification path to a caller-provided trust anchor.
    certificate_authority,
    /// Identify the exact leaf DER by its SHA-256 fingerprint without a CA path.
    /// CertificateVerify proves possession of the leaf key. The application
    /// authorizes the fingerprint separately. A lone leaf's validity period
    /// is not checked, matching the existing no-anchor path.
    leaf_fingerprint,
};

pub const LeafAuthorization = enum {
    authorized,
    rejected,
};

/// Caller-owned authorization for one parsed leaf. The callback runs after
/// chain validation and before the Certificate message succeeds.
pub const LeafPolicy = struct {
    context: ?*anyopaque,
    verify: *const fn (
        context: ?*anyopaque,
        parsed: *const Certificate.Parsed,
    ) LeafAuthorization,
};

/// Certificate validation policy.
pub const Policy = struct {
    /// Trust anchors for chain validation under `.certificate_authority`.
    /// If null, certificate parsing fails unless `insecure_no_chain_anchor`
    /// is set. That opt-in still extracts the leaf public key and lets
    /// CertificateVerify prove key possession, but it does not authenticate
    /// the chain to any trust root. `.leaf_fingerprint` does not read this field.
    bundle: ?*const Certificate.Bundle,
    /// Explicit test/demo escape hatch for self-signed fixtures. Production
    /// clients must leave this false and provide a bundle or select
    /// `.leaf_fingerprint`.
    insecure_no_chain_anchor: bool,
    /// Certificate identity mode. The default keeps CA path validation.
    identity: IdentityPolicy,
    /// Current time in seconds since the Unix epoch, for validity checks.
    now_sec: i64,
    /// This ASCII reference identifies the expected subjectAltName entry: a
    /// DNS name matches DNS-ID, and an IPv4 or IPv6 literal matches iPAddress
    /// (RFC 9525 §6.2.1). The caller owns IDNA conversion to A-labels. null
    /// disables the check.
    /// ClientHandshake.Config.host_name supplies the default value.
    host_name: ?[]const u8,
    /// Optional caller-owned leaf authorization, evaluated after chain
    /// validation. Null applies no additional identity policy.
    verify_leaf: ?*const LeafPolicy,
    /// Enforce TLS 1.3 certificate residual policy for the leaf's intended use.
    /// `.server_auth` requires KeyUsage.digitalSignature when KeyUsage is present,
    /// EKU serverAuth when EKU is present, and a TLS 1.3-compatible certificate
    /// signature algorithm. `.client_auth` mirrors that with EKU clientAuth.
    /// `.none` skips all leaf policy checks.
    leaf_usage: LeafUsage,
    /// Algorithms accepted for signatures appearing in certificates. This is the
    /// `signature_algorithms_cert` policy; when that extension is omitted, RFC
    /// 8446 §4.2.3 says `signature_algorithms` applies to certificates too.
    certificate_signature_schemes: []const SignatureScheme,

    /// The default policy: no trust anchor, no insecure opt-in, no hostname
    /// check, epoch time, server-auth leaf usage, and the backend's
    /// certificate signature schemes.
    pub const init: Policy = .{
        .bundle = null,
        .insecure_no_chain_anchor = false,
        .identity = .certificate_authority,
        .now_sec = 0,
        .host_name = null,
        .verify_leaf = null,
        .leaf_usage = .server_auth,
        .certificate_signature_schemes = capabilities.current.certificate_signature_schemes,
    };
};

// RFC 5280 §4.2.1.12 — id-kp-serverAuth (1.3.6.1.5.5.7.3.1).
const eku_server_auth_oid = [_]u8{ 0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01 };
// RFC 5280 §4.2.1.12 — id-kp-clientAuth (1.3.6.1.5.5.7.3.2).
const eku_client_auth_oid = [_]u8{ 0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x02 };
// RFC 5280 §4.2.1.12 — id-kp-anyExtendedKeyUsage (2.5.29.37.0).
const eku_any_oid = [_]u8{ 0x55, 0x1d, 0x25, 0x00 };

fn roleEkuOid(role: LeafUsage) ?[]const u8 {
    return switch (role) {
        .none => null,
        .server_auth => &eku_server_auth_oid,
        .client_auth => &eku_client_auth_oid,
    };
}
const key_usage_digital_signature: u4 = 0;
const key_usage_key_cert_sign: u4 = 5;

pub const VerifyServerAuthError = PolicyError || Certificate.ParseError;
pub const VerifyClientAuthError = PolicyError || Certificate.ParseError;

pub fn verifyServerAuth(parsed: Certificate.Parsed) VerifyServerAuthError!void {
    return verifyServerAuthWithSignatureSchemes(
        parsed,
        capabilities.current.certificate_signature_schemes,
    );
}

pub fn verifyServerAuthWithSignatureSchemes(
    parsed: Certificate.Parsed,
    certificate_signature_schemes: []const SignatureScheme,
) VerifyServerAuthError!void {
    return verifyLeafAuth(parsed, certificate_signature_schemes, &eku_server_auth_oid);
}

pub fn verifyClientAuth(parsed: Certificate.Parsed) VerifyClientAuthError!void {
    return verifyClientAuthWithSignatureSchemes(
        parsed,
        capabilities.current.certificate_signature_schemes,
    );
}

pub fn verifyClientAuthWithSignatureSchemes(
    parsed: Certificate.Parsed,
    certificate_signature_schemes: []const SignatureScheme,
) VerifyClientAuthError!void {
    return verifyLeafAuth(parsed, certificate_signature_schemes, &eku_client_auth_oid);
}

/// Shared leaf-auth policy for both server-auth and client-auth: X.509v3,
/// KeyUsage.digitalSignature when KU is present, the role-specific EKU when
/// EKU is present, and a TLS 1.3-compatible certificate signature algorithm.
fn verifyLeafAuth(
    parsed: Certificate.Parsed,
    certificate_signature_schemes: []const SignatureScheme,
    eku_oid: []const u8,
) VerifyClientAuthError!void {
    // RFC 8446 §4.4.2.2 — unless another certificate type is negotiated, the
    // leaf certificate must be X.509v3.
    if (parsed.version != .v3) return error.UnsupportedCertificateVersion;

    // RFC 8446 §4.4.2.2 — leaf certificates must permit CertificateVerify
    // signing via KeyUsage.digitalSignature when KeyUsage is present.
    if (!try parsed.allowsKeyUsage(key_usage_digital_signature))
        return error.CertificateKeyUsageRejected;

    // RFC 5280 §4.2.1.12 — when EKU is present it restricts certificate use;
    // the role-specific id-kp-{server,client}Auth OID is required.
    if (!try parsed.allowsExtKeyUsage(eku_oid))
        return error.CertificateExtendedKeyUsageRejected;

    try verifyCertificateSignatureAlgorithm(
        parsed.signature_algorithm,
        certificate_signature_schemes,
    );
}

pub fn verifyLeafPolicy(
    parsed: *const Certificate.Parsed,
    policy: *const Policy,
) PolicyError!void {
    const leaf_policy = policy.verify_leaf orelse return;
    if (leaf_policy.verify(leaf_policy.context, parsed) == .rejected)
        return error.CertificateLeafPolicyRejected;
}

pub fn certificateSignatureScheme(algorithm: Certificate.Algorithm) ?SignatureScheme {
    return switch (algorithm) {
        .sha256WithRSAEncryption => .rsa_pkcs1_sha256,
        .sha384WithRSAEncryption => .rsa_pkcs1_sha384,
        .sha512WithRSAEncryption => .rsa_pkcs1_sha512,
        .ecdsa_with_SHA256 => .ecdsa_secp256r1_sha256,
        .ecdsa_with_SHA384 => .ecdsa_secp384r1_sha384,
        .ecdsa_with_SHA512 => .ecdsa_secp521r1_sha512,
        .rsassaPss_with_SHA256 => .rsa_pss_rsae_sha256,
        .rsassaPss_with_SHA384 => .rsa_pss_rsae_sha384,
        .rsassaPss_with_SHA512 => .rsa_pss_rsae_sha512,
        .curveEd25519 => .ed25519,
        // RFC 9881 §2, draft-ietf-tls-mldsa-06 §3 — one code point per FIPS
        // 204 set, the same OID in chains and CertificateVerify.
        .ml_dsa_44 => .mldsa44,
        .ml_dsa_65 => .mldsa65,
        .ml_dsa_87 => .mldsa87,
        else => null,
    };
}

pub fn verifyCertificateSignatureAlgorithm(
    algorithm: Certificate.Algorithm,
    certificate_signature_schemes: []const SignatureScheme,
) PolicyError!void {
    const scheme = certificateSignatureScheme(algorithm) orelse
        return error.CertificateSignatureAlgorithmRejected;
    if (mem.findScalar(SignatureScheme, certificate_signature_schemes, scheme) == null)
        return error.CertificateSignatureAlgorithmRejected;
}

pub const VerifyIssuerUsageError = PolicyError || Certificate.ParseError;

// RFC 5280 §4.2.1.9, §4.2.1.3 and §4.2.1.12 — every certificate used to
// issue another certificate must assert cA, permit keyCertSign when KeyUsage
// is present, and, when it carries an EKU extension, be authorized for the
// leaf's role: the EKU must contain the role OID or id-kp-anyExtendedKeyUsage
// (#155, nested EKU as Go crypto/x509 and webpki enforce; OpenSSL
// X509_PURPOSE_SSL_* is stricter and rejects an anyEKU-only issuer, verified
// with openssl 3.6.5 `verify -purpose sslserver`, so tls deliberately
// diverges from OpenSSL on the anyEKU control).
pub fn verifyIssuerUsage(issuer: Certificate.Parsed, role: LeafUsage) VerifyIssuerUsageError!void {
    if (!issuer.is_ca) return error.CertificateIssuerNotCa;
    if (!try issuer.allowsKeyUsage(key_usage_key_cert_sign))
        return error.CertificateIssuerNotCa;
    if (roleEkuOid(role)) |oid| {
        if (!try issuer.allowsExtKeyUsage(oid) and !try issuer.allowsExtKeyUsage(&eku_any_oid))
            return error.CertificateExtendedKeyUsageRejected;
    }
    // pathLenConstraint is enforced over the whole anchored path in
    // certificate.zig (RFC 5280 §6.1, #118); this per-issuer check has no
    // path context.
}

pub const VerifyAgainstBundleError = PolicyError ||
    Certificate.ParseError ||
    Certificate.Parsed.VerifyError ||
    error{CertificateIssuerNotFound};

// The trust anchor is NOT exempt from the issuer EKU check: RFC 5280 §6.1
// treats the anchor as an input, but OpenSSL 3.6.5 applies its purpose check
// to the anchor too — `openssl verify -purpose sslserver` rejects a chain
// whose emailProtection-only root anchors a serverAuth leaf with error 26
// "unsuitable certificate purpose" at the anchor's depth (verified locally,
// tests/fixtures/eku/README.md), and tls matches.
/// Find an anchor issued to `subject` and verify the link. Every certificate
/// in the bundle is considered, so two roots sharing one subject name are
/// both plausible candidates; the first one whose validity, issuer usage, and
/// signature pass is returned. An anchor that has expired or is not yet valid
/// at `now_sec` cannot authenticate the chain.
pub fn findVerifiedIssuerInBundle(
    bundle: *const Certificate.Bundle,
    subject: Certificate.Parsed,
    now_sec: i64,
    role: LeafUsage,
) VerifyAgainstBundleError!Certificate.Parsed {
    const bytes = bundle.bytes.items;
    var offset: usize = 0;
    var matched_any = false;
    var first_error: ?VerifyAgainstBundleError = null;
    while (offset < bytes.len) {
        const start = std.math.cast(u32, offset) orelse break;
        const outer = Certificate.der.Element.parse(bytes, start) catch break;
        if (outer.identifier.class != .universal or
            outer.identifier.tag != .sequence or
            outer.identifier.pc != .constructed)
            break;
        const end: usize = outer.slice.end;
        if (end <= offset) break;
        const issuer_cert: Certificate = .{ .buffer = bytes[offset..end], .index = 0 };
        offset = end;
        const issuer = issuer_cert.parse() catch continue;
        if (!mem.eql(u8, issuer.subject(), subject.issuer())) continue;
        matched_any = true;

        if (now_sec < issuer.validity.not_before) {
            if (first_error == null) first_error = error.CertificateNotYetValid;
            continue;
        }
        if (now_sec > issuer.validity.not_after) {
            if (first_error == null) first_error = error.CertificateExpired;
            continue;
        }
        verifyIssuerUsage(issuer, role) catch |err| {
            if (first_error == null) first_error = err;
            continue;
        };
        subject.verify(issuer, now_sec) catch |err| {
            if (first_error == null) first_error = err;
            continue;
        };
        return issuer;
    }
    if (matched_any) return first_error orelse error.CertificateIssuerNotFound;
    return error.CertificateIssuerNotFound;
}

pub fn verifyAgainstBundle(
    bundle: *const Certificate.Bundle,
    subject: Certificate.Parsed,
    now_sec: i64,
    role: LeafUsage,
) VerifyAgainstBundleError!void {
    _ = try findVerifiedIssuerInBundle(bundle, subject, now_sec, role);
}

const fuzz_algorithms = [_]Certificate.Algorithm{
    .sha1WithRSAEncryption,
    .sha256WithRSAEncryption,
    .ecdsa_with_SHA256,
    .ecdsa_with_SHA384,
    .curveEd25519,
    .rsassaPss_with_SHA256,
    .md5WithRSAEncryption,
};

fn fuzzParsed(input: []const u8) Certificate.Parsed {
    const extension = input[3..];
    const slice: Certificate.Parsed.Slice = .{ .start = 0, .end = @intCast(extension.len) };
    const version: Certificate.Version = switch ((input[2] >> 1) % 3) {
        0 => .v1,
        1 => .v2,
        else => .v3,
    };
    return .{
        .certificate = .{ .buffer = extension, .index = 0 },
        .issuer_slice = .empty,
        .subject_slice = .empty,
        .common_name_slice = .empty,
        .signature_slice = .empty,
        .signature_algorithm = fuzz_algorithms[input[1] % fuzz_algorithms.len],
        .pub_key_algo = .{ .curveEd25519 = {} },
        .pub_key_slice = .empty,
        .message_slice = .empty,
        .subject_alt_name_slice = .empty,
        .key_usage_slice = slice,
        .ext_key_usage_slice = slice,
        .name_constraints_slice = .empty,
        .name_constraints_critical = false,
        .is_ca = input[2] & 1 != 0,
        .basic_constraints_path_len = null,
        .validity = .{ .not_before = 0, .not_after = 0 },
        .version = version,
    };
}

fn fuzzPolicy(_: void, input: []const u8) !void {
    if (input.len < 3) return;
    const parsed = fuzzParsed(input);
    switch (input[0] % 4) {
        0 => verifyServerAuth(parsed) catch return,
        1 => verifyClientAuth(parsed) catch return,
        2 => verifyIssuerUsage(parsed, .server_auth) catch return,
        else => verifyCertificateSignatureAlgorithm(
            parsed.signature_algorithm,
            &.{ .ecdsa_secp256r1_sha256, .rsa_pss_rsae_sha256 },
        ) catch return,
    }
}

// RFC 9881 §2 — ML-DSA certificate signatures map to their TLS code points,
// and an accepted-scheme list without the matching scheme rejects the chain.
test "certificate policy: ML-DSA chain schemes map and gate" {
    try testing.expectEqual(
        SignatureScheme.mldsa44,
        certificateSignatureScheme(.ml_dsa_44),
    );
    try testing.expectEqual(
        SignatureScheme.mldsa65,
        certificateSignatureScheme(.ml_dsa_65),
    );
    try testing.expectEqual(
        SignatureScheme.mldsa87,
        certificateSignatureScheme(.ml_dsa_87),
    );
    try verifyCertificateSignatureAlgorithm(.ml_dsa_65, &.{.mldsa65});
    try testing.expectError(
        error.CertificateSignatureAlgorithmRejected,
        verifyCertificateSignatureAlgorithm(.ml_dsa_65, &.{.ecdsa_secp256r1_sha256}),
    );
}

// RFC 5280 §4.2.1.3, §4.2.1.12 and RFC 8446 §4.4.2.2 — synthetic Parsed
// values keep slice bounds valid while hostile extension DER drives every
// leaf/issuer policy helper without a panic.
test "fuzz: certificate policy helpers handle hostile Parsed values" {
    try fuzz_compat.fuzzBytes(fuzzPolicy, {}, .{
        .corpus = &.{
            "\x00\x02\x04\x03\x02\x07\x80",
            "\x01\x05\x04\x30\x0a\x06\x08\x2b\x06\x01\x05\x05\x07\x03\x02",
            "\x02\x02\x05\x03\x02\x07\x04",
            "\x03\x06\x04",
            "\x00\x02\x04\x03\x82\xff\xff",
            &.{},
        },
    });
}
