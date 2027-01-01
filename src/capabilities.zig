//! Public compile-time capability discovery for the selected crypto backend.
//!
//! Every table here is comptime data held in .rodata: a query scans at most
//! eight entries and allocates nothing.
//!
//! Every answer is build policy, chosen from the backend and the approval flag
//! at compile time. None of them probes the linked library, so none is a
//! provider guarantee. For the post-quantum groups the evidence is the test
//! "every advertised PQ group negotiates against the linked provider", which
//! completes a handshake over each group a row lists, in every backend lane.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;

const backend = @import("crypto");

const CipherSuite = @import("cipher_suite.zig").CipherSuite;
const kex = @import("kex.zig");
const NamedGroup = kex.NamedGroup;
const SignatureScheme = @import("signature_scheme.zig").SignatureScheme;

pub const Backend = backend.Backend;

/// Handshake endpoint a capability question applies to. Roles are queried
/// separately because a backend can implement one direction of a group before
/// the other, and a server additionally needs a configured keypair.
pub const Role = enum { client, server };

/// One backend's capability table.
///
/// Groups are slices, not `std.EnumSet(NamedGroup)`: that enum is
/// non-exhaustive `enum(u16)`, so a set over it would be 8 KiB and would index
/// out of range for a peer group the engine has never heard of. A slice turns
/// an unknown group into a miss, which is the answer negotiation needs.
pub const Profile = struct {
    /// Cipher suites offered in ClientHello (RFC 8446 §4.1.2).
    cipher_suites: []const CipherSuite,
    /// Groups usable in a client key share (RFC 8446 §4.2.7, §4.2.8).
    client_groups: []const NamedGroup,
    /// Groups usable in a server key share (RFC 8446 §4.2.7, §4.2.8).
    server_groups: []const NamedGroup,
    /// CertificateVerify schemes (RFC 8446 §4.4.3).
    certificate_verify_schemes: []const SignatureScheme,
    /// Certificate-chain signature schemes (RFC 8446 §4.4.2.2).
    certificate_signature_schemes: []const SignatureScheme,
};

/// Every cipher suite the engine implements, including ChaCha20-Poly1305.
const all_cipher_suites: []const CipherSuite = &.{
    .aes_128_gcm_sha256,
    .aes_256_gcm_sha384,
    .chacha20_poly1305_sha256,
};

/// NIST-approved cipher suites. ChaCha20-Poly1305 is not an approved algorithm.
const approved_cipher_suites: []const CipherSuite = &.{
    .aes_128_gcm_sha256,
    .aes_256_gcm_sha384,
};

/// Every group the engine implements.
const all_groups: []const NamedGroup = &.{
    .x25519,
    .secp256r1,
    .secp384r1,
    .mlkem768,
    .mlkem1024,
    .x25519_mlkem768,
    .secp256r1_mlkem768,
    .secp384r1_mlkem1024,
};

/// Approved key agreement: P-256, P-384, and standalone ML-KEM. FIPS 140-3 IG
/// excludes X25519. FIPS 203 approves ML-KEM, so the standalone groups belong
/// here even though the RFC 10024 hybrid composition does not: that
/// composition is this library's own construction, and it stays out.
/// `kem_groups` is empty by default in both roles, so this list makes the
/// groups available without changing the wire.
const approved_groups: []const NamedGroup = &.{
    .secp256r1,
    .secp384r1,
    .mlkem768,
    .mlkem1024,
};

/// Certificate-chain signature schemes with an in-tree verifier (RFC 8446
/// §4.4.2.2). Backend-conditional schemes are appended by
/// `withBackendSchemes`.
const classical_chain_signature_schemes: []const SignatureScheme = &.{
    .rsa_pkcs1_sha256,
    .rsa_pkcs1_sha384,
    .rsa_pkcs1_sha512,
    .ecdsa_secp256r1_sha256,
    .ecdsa_secp384r1_sha384,
    .rsa_pss_rsae_sha256,
    .rsa_pss_rsae_sha384,
    .rsa_pss_rsae_sha512,
    .ed25519,
};

/// ECDSA P-521/SHA-512 needs the compiled fastp engine on native: Zig 0.17
/// std.crypto has no P-521 curve arithmetic, so there is no std fallback.
/// Libcrypto lanes use the same compiled engine for signing and the linked
/// library for EVP verification. Both capability predicates are comptime.
const p521_ecdsa_supported: bool = backend.supportsCurve(.p521) and
    backend.supportsScheme(.ecdsa_p521_sha512);
const p521_scheme_count: usize = if (p521_ecdsa_supported) 1 else 0;

/// ML-DSA chain schemes, one row per parameter set with the seam's name for
/// it. Presence follows `crypto.mldsa.supports`, which is comptime: a header
/// set without the provider symbols drops the scheme instead of advertising
/// it. Native always has all three in std.
const mldsa_chain_signature_schemes = [_]struct {
    scheme: SignatureScheme,
    set: backend.mldsa.ParameterSet,
}{
    .{ .scheme = .mldsa44, .set = .mldsa44 },
    .{ .scheme = .mldsa65, .set = .mldsa65 },
    .{ .scheme = .mldsa87, .set = .mldsa87 },
};

const mldsa_scheme_count = blk: {
    var count: usize = 0;
    for (mldsa_chain_signature_schemes) |row| {
        if (backend.mldsa.supports(row.set)) count += 1;
    }
    break :blk count;
};

/// Append the backend-conditional code points to a base list: P-521/SHA-512
/// after P-384/SHA-384 when this build verifies it, then the ML-DSA sets this
/// build can verify. Chain signatures and CertificateVerify share the same
/// conditional set.
fn withBackendSchemes(
    comptime base: []const SignatureScheme,
) [base.len + p521_scheme_count + mldsa_scheme_count]SignatureScheme {
    var out: [base.len + p521_scheme_count + mldsa_scheme_count]SignatureScheme = undefined;
    var i: usize = 0;
    for (base) |scheme| {
        out[i] = scheme;
        i += 1;
        if (p521_ecdsa_supported and scheme == .ecdsa_secp384r1_sha384) {
            out[i] = .ecdsa_secp521r1_sha512;
            i += 1;
        }
    }
    inline for (mldsa_chain_signature_schemes) |row| {
        if (backend.mldsa.supports(row.set)) {
            out[i] = row.scheme;
            i += 1;
        }
    }
    assert(i == out.len);
    return out;
}

/// Certificate-chain signature schemes (RFC 8446 §4.4.2.2): the classical
/// in-tree set plus the backend-conditional schemes this build can verify.
const chain_scheme_list = withBackendSchemes(classical_chain_signature_schemes);
const chain_signature_schemes: []const SignatureScheme = &chain_scheme_list;

/// Approved-only CertificateVerify keeps Ed25519 out: signing and verification
/// run in tree, outside the linked FIPS module. This is an algorithm-policy
/// choice, not a claim that FIPS 186-5 excludes EdDSA.
const classical_approved_verify_schemes: []const SignatureScheme = &.{
    .ecdsa_secp256r1_sha256,
    .ecdsa_secp384r1_sha384,
    .rsa_pss_rsae_sha256,
    .rsa_pss_rsae_sha384,
};

const approved_verify_list = withBackendSchemes(classical_approved_verify_schemes);
const approved_verify_schemes: []const SignatureScheme = &approved_verify_list;

/// CertificateVerify schemes the libcrypto backends negotiate (RFC 8446
/// §4.4.3). Ed25519 signs and verifies in tree, like ECDSA. RSA-PSS with
/// SHA-512 is absent here and present in the native row; the two lists stay
/// independent so neither grows by accident.
///
/// ecdsa_secp521r1_sha512 is appended by `withBackendSchemes` where the
/// compiled fastp engine backs P-521 signing and the linked library backs EVP
/// verification (#237).
const classical_provider_verify_schemes: []const SignatureScheme = &.{
    .ecdsa_secp256r1_sha256,
    .ecdsa_secp384r1_sha384,
    .rsa_pss_rsae_sha256,
    .rsa_pss_rsae_sha384,
    .ed25519,
};

const provider_verify_list = withBackendSchemes(classical_provider_verify_schemes);
const provider_verify_schemes: []const SignatureScheme = &provider_verify_list;

/// CertificateVerify schemes native signs and verifies in tree: ECDSA,
/// Ed25519, and RSA-PSS at all three hashes.
const classical_native_verify_schemes: []const SignatureScheme = &.{
    .ecdsa_secp256r1_sha256,
    .ecdsa_secp384r1_sha384,
    .rsa_pss_rsae_sha256,
    .rsa_pss_rsae_sha384,
    .rsa_pss_rsae_sha512,
    .ed25519,
};

const native_verify_list = withBackendSchemes(classical_native_verify_schemes);
const native_verify_schemes: []const SignatureScheme = &native_verify_list;

const native: Profile = .{
    .cipher_suites = all_cipher_suites,
    .client_groups = all_groups,
    .server_groups = all_groups,
    .certificate_verify_schemes = native_verify_schemes,
    .certificate_signature_schemes = chain_signature_schemes,
};

const openssl: Profile = .{
    .cipher_suites = all_cipher_suites,
    .client_groups = all_groups,
    .server_groups = all_groups,
    .certificate_verify_schemes = provider_verify_schemes,
    .certificate_signature_schemes = chain_signature_schemes,
};

/// Approved-algorithm capability table. `-Dcrypto-approved-only=true` selects
/// this table when OpenSSL headers are active.
///
/// This narrows negotiation to algorithms a NIST-approved FIPS policy covers.
/// It is not a validation claim: tls is not a FIPS 140-3 validated module, and
/// the TLS key schedule runs outside the linked module. The caller supplies
/// Hello randoms. Classical ephemeral keys and ECDSA nonces use OS entropy.
/// On OpenSSL, the transcript hash and EC key construction also run outside
/// the provider. ECDSA P-256/SHA-256,
/// P-384/SHA-384, and (where fastp compiles) P-521/SHA-512 verification calls
/// EVP_DigestVerify on the libcrypto backends, and ML-DSA verification and
/// signing call the provider (#245); RSA and Ed25519 signature verification run
/// in tree (#183).
/// `PRODUCTION_READINESS.md` lists what runs where.
const openssl_approved: Profile = .{
    .cipher_suites = approved_cipher_suites,
    .client_groups = approved_groups,
    .server_groups = approved_groups,
    .certificate_verify_schemes = approved_verify_schemes,
    .certificate_signature_schemes = chain_signature_schemes,
};

const aws_lc: Profile = .{
    .cipher_suites = all_cipher_suites,
    .client_groups = all_groups,
    .server_groups = all_groups,
    .certificate_verify_schemes = provider_verify_schemes,
    .certificate_signature_schemes = chain_signature_schemes,
};

/// FIPS 140-3 narrowed capability table. ECDSA P-256/SHA-256, P-384/SHA-384,
/// and (where fastp compiles) P-521/SHA-512 verification calls
/// EVP_DigestVerify on the linked libcrypto, and ML-DSA verification runs in
/// the provider (#245). RSA and Ed25519 signatures verify in tree (#183).
/// `-Dcrypto-approved-only=true` selects this table when AWS-LC headers are
/// active. The caller is responsible for ensuring the linked AWS-LC libcrypto
/// is actually a FIPS-validated build. No runtime provider probing is
/// performed by tls.
const aws_lc_approved: Profile = .{
    .cipher_suites = approved_cipher_suites,
    .client_groups = approved_groups,
    .server_groups = approved_groups,
    .certificate_verify_schemes = approved_verify_schemes,
    .certificate_signature_schemes = chain_signature_schemes,
};

const boringssl: Profile = .{
    .cipher_suites = all_cipher_suites,
    .client_groups = all_groups,
    .server_groups = all_groups,
    .certificate_verify_schemes = provider_verify_schemes,
    .certificate_signature_schemes = chain_signature_schemes,
};

/// Backend identity inferred from the selected libcrypto headers and FIPS
/// policy.
pub const active_backend: Backend = backend.active;

/// Selects the NIST-approved row over the full one.
pub const approved_only: bool = backend.approved_only;

/// The row the selected crypto backend and approval policy resolve to.
pub const current: Profile = switch (active_backend) {
    .native => native,
    .openssl => openssl,
    .@"openssl-approved" => openssl_approved,
    .@"aws-lc" => aws_lc,
    .@"aws-lc-approved" => aws_lc_approved,
    .boringssl => boringssl,
};

/// TLS 1.3 cipher suites this build advertises. An approved-only build
/// advertises AES-GCM only.
pub const cipher_suites = current.cipher_suites;

/// RFC 10024 groups that tls implements. Backend support remains selectable.
pub const hybrid_groups = [_]NamedGroup{
    .x25519_mlkem768,
    .secp256r1_mlkem768,
    .secp384r1_mlkem1024,
};

/// Standalone ML-KEM groups from draft-ietf-tls-mlkem §4. Backend support
/// remains selectable, and neither role enables these groups by default.
pub const kem_groups = [_]NamedGroup{ .mlkem768, .mlkem1024 };

/// Private client key slots needed by this build, not by the registry.
pub const standalone_kem_slot_count = blk: {
    var count: usize = 0;
    for (current.client_groups) |group| {
        if (group.kemParameterSet() != null) count += 1;
    }
    break :blk count;
};

comptime {
    assert(cipher_suites.len > 0);
    assert(current.certificate_verify_schemes.len > 0);
    assert(current.certificate_signature_schemes.len > 0);
    // Without X25519 or P-256 a role could not send or answer a key share at
    // all, so every row must offer at least one of them.
    assert(containsGroup(current.client_groups, .x25519) or
        containsGroup(current.client_groups, .secp256r1));
    assert(containsGroup(current.server_groups, .x25519) or
        containsGroup(current.server_groups, .secp256r1));
    // A backend that implements any hybrid group for clients must resolve a
    // non-empty recommended policy, or the default silently means "classical"
    // on a build that could do better.
    if (blk: {
        for (hybrid_groups) |group| {
            if (!supportsGroup(.client, group)) continue;
            break :blk true;
        }
        break :blk false;
    }) {
        assert(HybridPolicy.recommended.supported_groups.len > 0);
    }
    // P-384 and the hybrid groups are implemented for both roles or for
    // neither; a one-sided row would fail mid-handshake instead of at
    // negotiation.
    assert(containsGroup(current.client_groups, .secp384r1) ==
        containsGroup(current.server_groups, .secp384r1));
    for (hybrid_groups) |group| {
        assert(containsGroup(current.client_groups, group) ==
            containsGroup(current.server_groups, group));
        // A row may omit a hybrid the backend could answer (the approved rows
        // do), but never list one whose ML-KEM parameter set the backend
        // family lacks. This is the cheap half of the check: it compares the
        // row to the backend family's static answer, not to the linked
        // library. A provider that claims a set it cannot run is caught only
        // by the negotiating test, "every advertised PQ group negotiates
        // against the linked provider".
        if (containsGroup(current.client_groups, group)) {
            assert(backend.supportsParameterSet(group.hybridSpec().?.parameter_set));
        }
    }
    var standalone_slot_count: usize = 0;
    for (current.client_groups) |group| {
        if (group.kemParameterSet() != null) standalone_slot_count += 1;
    }
    assert(standalone_slot_count == standalone_kem_slot_count);
    for (kem_groups) |group| {
        assert(containsGroup(current.client_groups, group) ==
            containsGroup(current.server_groups, group));
        assert(containsGroup(current.client_groups, group) ==
            backend.supportsParameterSet(group.kemParameterSet().?));
    }
    if (active_backend == .native) {
        assert(containsGroup(current.client_groups, .secp256r1));
        assert(containsGroup(current.server_groups, .secp256r1));
        assert(containsGroup(current.client_groups, .secp384r1));
        assert(containsGroup(current.server_groups, .secp384r1));
        assert(containsGroup(current.client_groups, .x25519_mlkem768));
        assert(containsGroup(current.server_groups, .x25519_mlkem768));
        assert(containsGroup(current.client_groups, .secp256r1_mlkem768));
        assert(containsGroup(current.server_groups, .secp256r1_mlkem768));
        assert(containsGroup(current.client_groups, .secp384r1_mlkem1024));
        assert(containsGroup(current.server_groups, .secp384r1_mlkem1024));
        assert(containsGroup(current.client_groups, .mlkem768));
        assert(containsGroup(current.server_groups, .mlkem768));
        assert(containsGroup(current.client_groups, .mlkem1024));
        assert(containsGroup(current.server_groups, .mlkem1024));
    }
    if (active_backend != .native) {
        assertApprovedSubset(openssl_approved, openssl);
        assertApprovedSubset(aws_lc_approved, aws_lc);
    }
}

/// Assert an approved row only ever narrows its unapproved sibling, so a
/// policy build cannot negotiate an algorithm the full build lacks.
fn assertApprovedSubset(comptime approved: Profile, comptime base: Profile) void {
    assertSubset(approved.cipher_suites, base.cipher_suites);
    assertSubset(approved.client_groups, base.client_groups);
    assertSubset(approved.server_groups, base.server_groups);
    assertSubset(approved.certificate_verify_schemes, base.certificate_verify_schemes);
    assertSubset(approved.certificate_signature_schemes, base.certificate_signature_schemes);
}

fn assertSubset(comptime subset: anytype, comptime base: anytype) void {
    for (subset) |item| {
        var found = false;
        for (base) |candidate| {
            if (item == candidate) {
                found = true;
                break;
            }
        }
        assert(found);
    }
}

/// Report whether `groups` lists `group`. An unknown group misses instead of
/// indexing, so a hostile supported_groups value stays harmless.
fn containsGroup(groups: []const NamedGroup, group: NamedGroup) bool {
    return std.mem.findScalar(NamedGroup, groups, group) != null;
}

pub const HybridPolicyError = error{
    /// The group list or initial-share relation is malformed.
    InvalidHybridPolicy,
    /// The selected backend identity prohibits a known hybrid group.
    HybridGroupUnavailable,
};

pub const KemPolicyError = error{
    /// The standalone KEM list or its share relation is malformed.
    InvalidKemPolicy,
    /// The selected backend identity prohibits a known standalone KEM group.
    KemGroupUnavailable,
};

/// Report whether this build advertises `suite`.
pub fn supportsCipherSuite(suite: CipherSuite) bool {
    for (cipher_suites) |advertised| {
        if (advertised == suite) return true;
    }
    return false;
}

/// Report whether this build advertises `scheme` for CertificateVerify.
pub fn supportsCertificateVerifyScheme(scheme: SignatureScheme) bool {
    for (current.certificate_verify_schemes) |supported| {
        if (supported == scheme) return true;
    }
    return false;
}

/// Report whether this build accepts `scheme` in a certificate chain.
pub fn supportsCertificateSignatureScheme(scheme: SignatureScheme) bool {
    for (current.certificate_signature_schemes) |supported| {
        if (scheme == supported) return true;
    }
    return false;
}

/// Report whether one role can use `group` with the active backend. An
/// approved-only build answers false for X25519 and every hybrid group.
///
/// The answer is build policy: it reads the capability row this build selected
/// and does not probe the linked library, so it is not a provider guarantee.
/// The evidence that the provider can answer each advertised post-quantum
/// group is the test "every advertised PQ group negotiates against the linked
/// provider", which runs in every backend lane.
pub fn supportsGroup(role: Role, group: NamedGroup) bool {
    const groups = switch (role) {
        .client => current.client_groups,
        .server => current.server_groups,
    };
    return containsGroup(groups, group);
}

/// Report whether one role can use an RFC 10024 group with the active backend.
/// A classical or unknown group is never a hybrid answer. Like `supportsGroup`,
/// this is build policy and not a provider guarantee; the negotiating test
/// "every advertised PQ group negotiates against the linked provider" is the
/// evidence.
pub fn supportsHybridGroup(role: Role, group: NamedGroup) bool {
    if (group.hybridSpec() == null) return false;
    return supportsGroup(role, group);
}

/// Report whether one role can use a standalone ML-KEM group. Classical,
/// hybrid, and unknown groups are never standalone KEM answers. The answer
/// combines the build's capability row with `crypto.supportsParameterSet`,
/// which reports what the backend family implements, not what the linked
/// library exports. Neither probes the provider; the negotiating test "every
/// advertised PQ group negotiates against the linked provider" is the
/// evidence.
pub fn supportsKemGroup(role: Role, group: NamedGroup) bool {
    const parameter_set = group.kemParameterSet() orelse return false;
    if (!backend.supportsParameterSet(parameter_set)) return false;
    return supportsGroup(role, group);
}

/// Validate a borrowed standalone ML-KEM group list before key generation or
/// wire I/O. Only the two codepoints with a crypto ParameterSet are accepted.
pub fn validateKemGroups(
    role: Role,
    groups: []const NamedGroup,
) KemPolicyError!void {
    if (groups.len > kem_groups.len) return error.InvalidKemPolicy;
    for (groups, 0..) |group, index| {
        if (group.kemParameterSet() == null) return error.InvalidKemPolicy;
        for (groups[0..index]) |earlier| {
            if (earlier == group) return error.InvalidKemPolicy;
        }
    }
    for (groups) |group| {
        if (!supportsKemGroup(role, group)) return error.KemGroupUnavailable;
    }
}

/// Validate a borrowed RFC 10024 group list before key generation or wire I/O.
pub fn validateHybridGroups(
    role: Role,
    groups: []const NamedGroup,
) HybridPolicyError!void {
    if (groups.len > hybrid_groups.len) return error.InvalidHybridPolicy;
    for (groups, 0..) |group, i| {
        if (group.hybridSpec() == null) return error.InvalidHybridPolicy;
        for (groups[0..i]) |earlier| {
            if (earlier == group) return error.InvalidHybridPolicy;
        }
    }
    for (groups) |group| {
        if (!supportsHybridGroup(role, group)) return error.HybridGroupUnavailable;
    }
}

/// RFC 10024 hybrid negotiation policy for one handshake role.
/// What a client does when the server selects a classical group. RFC 10024
/// offers hybrids alongside the classical groups, so a server may still answer
/// X25519 or P-256; `.reject` turns that into `ClassicalKeyExchangeRejected`
/// instead of a silent downgrade.
pub const ClassicalFallback = enum { allow, reject };

// ast-grep-ignore: public-struct-field-default -- options bag: caller sets the lists.
pub const HybridPolicy = struct {
    /// Hybrid groups advertised in supported_groups. Caller-owned; the slice
    /// must outlive the handshake because HRR reuses it verbatim.
    supported_groups: []const NamedGroup,
    /// Optional hybrid key_share sent in ClientHello1. It must also appear in
    /// supported_groups. null advertises support without an initial share,
    /// allowing a server to select the group through HelloRetryRequest.
    initial_key_share: ?NamedGroup,
    /// Default `.allow`: any offered classical group is accepted. `.reject`
    /// aborts a handshake whose ServerHello selects a classical group. A
    /// standalone ML-KEM selection is post-quantum, not classical fallback.
    classical_fallback: ClassicalFallback = .allow,

    /// Hybrid negotiation disabled: no advertised groups and no initial share.
    pub const empty: HybridPolicy = .{ .supported_groups = &.{}, .initial_key_share = null };

    /// The default policy: advertise and share the one hybrid group this build
    /// implements best. X25519MLKEM768 is the group every deployed stack
    /// offers first (RFC 10024 §2), so a client that shares it costs a server
    /// nothing to answer. Resolves to `.empty` only when the backend has no
    /// hybrid group at all, which keeps an approved-only build's classical
    /// first flight. A caller that wants classical-only key exchange writes
    /// `.hybrid = .empty` explicitly.
    pub const recommended: HybridPolicy = if (supportsHybridGroup(.client, .x25519_mlkem768))
        .{ .supported_groups = &.{.x25519_mlkem768}, .initial_key_share = .x25519_mlkem768 }
    else if (supportsHybridGroup(.client, .secp256r1_mlkem768))
        .{ .supported_groups = &.{.secp256r1_mlkem768}, .initial_key_share = .secp256r1_mlkem768 }
    else
        .empty;

    /// Validate the compiled support, group list, and initial-share relation.
    pub fn validate(self: HybridPolicy) HybridPolicyError!void {
        if (self.initial_key_share) |group| {
            if (!containsGroup(self.supported_groups, group))
                return error.InvalidHybridPolicy;
        }
        try validateHybridGroups(.client, self.supported_groups);
        if (self.classical_fallback == .reject and !hasHybridGroup(self.supported_groups))
            return error.HybridGroupUnavailable;
    }

    /// Report whether this policy requires a P-384 keypair.
    pub fn requiresP384(self: HybridPolicy) bool {
        for (self.supported_groups) |group| {
            const spec = group.hybridSpec() orelse continue;
            if (spec.classical_group == .secp384r1) return true;
        }
        return false;
    }
};

fn hasHybridGroup(groups: []const NamedGroup) bool {
    for (groups) |group| {
        if (group.hybridSpec() != null) return true;
    }
    return false;
}

/// Report whether a group list requires a P-384 keypair.
pub fn requiresP384(groups: []const NamedGroup) bool {
    const policy: HybridPolicy = .{ .supported_groups = groups, .initial_key_share = null };
    return policy.requiresP384();
}

/// Hybrid groups a server of this build accepts by default, in server
/// preference order: both ML-KEM-768 hybrids. A server needs no extra keypair
/// to answer either, because it encapsulates to whatever share the client sent.
/// `secp384r1_mlkem1024` is deliberately absent: answering it needs a P-384
/// keypair on every connection, so a default that named it would make
/// `ServerConfig.validate` fail for a server that never configured one. A
/// server that wants the CNSA-flavoured group opts in with that keypair.
pub const recommended_server_groups: []const NamedGroup =
    if (supportsHybridGroup(.server, .x25519_mlkem768) and
    supportsHybridGroup(.server, .secp256r1_mlkem768))
        &.{ .x25519_mlkem768, .secp256r1_mlkem768 }
    else if (supportsHybridGroup(.server, .x25519_mlkem768))
        &.{.x25519_mlkem768}
    else if (supportsHybridGroup(.server, .secp256r1_mlkem768))
        &.{.secp256r1_mlkem768}
    else
        &.{};

test "active backend identity matches the crypto backend" {
    try testing.expectEqualStrings(@tagName(backend.active), @tagName(active_backend));
    try testing.expectEqual(backend.approved_only, approved_only);
}

test "signature capability queries match the active backend" {
    for (SignatureScheme.supported_handshake) |scheme| {
        const advertised = std.mem.findScalar(
            SignatureScheme,
            current.certificate_verify_schemes,
            scheme,
        ) != null;
        try testing.expectEqual(advertised, supportsCertificateVerifyScheme(scheme));
    }
    for (SignatureScheme.supported_certificate) |scheme| {
        const advertised = std.mem.findScalar(
            SignatureScheme,
            current.certificate_signature_schemes,
            scheme,
        ) != null;
        try testing.expectEqual(advertised, supportsCertificateSignatureScheme(scheme));
    }
}

// RFC 10024 §7 — public capability queries cover exactly the implemented groups.
test "hybrid capability queries match the active backend" {
    for (hybrid_groups) |group| {
        try testing.expectEqual(
            supportsGroup(.client, group),
            supportsHybridGroup(.client, group),
        );
        try testing.expectEqual(
            supportsGroup(.server, group),
            supportsHybridGroup(.server, group),
        );
    }
    try testing.expect(!supportsHybridGroup(.client, .x25519));
    try testing.expect(!supportsHybridGroup(.server, .secp256r1));
    const unknown: NamedGroup = @fromBackingInt(0xdead);
    try testing.expect(!supportsHybridGroup(.client, unknown));
    try testing.expect(!supportsHybridGroup(.server, unknown));

    for (hybrid_groups) |group| {
        if (approved_only) {
            try testing.expect(!supportsHybridGroup(.client, group));
            try testing.expect(!supportsHybridGroup(.server, group));
        } else {
            try testing.expect(supportsHybridGroup(.client, group));
            try testing.expect(supportsHybridGroup(.server, group));
        }
    }
}

// RFC 10024 §7 — policy validation rejects non-hybrid, duplicate, and oversized lists.
test "validateHybridGroups reports local policy faults" {
    try testing.expectError(
        error.InvalidHybridPolicy,
        validateHybridGroups(.client, &.{
            .x25519_mlkem768,
            .secp256r1_mlkem768,
            .secp384r1_mlkem1024,
            .x25519_mlkem768,
        }),
    );
    try testing.expectError(
        error.InvalidHybridPolicy,
        validateHybridGroups(.client, &.{.x25519}),
    );
    try testing.expectError(
        error.InvalidHybridPolicy,
        validateHybridGroups(.client, &.{
            .x25519_mlkem768,
            .x25519_mlkem768,
        }),
    );
    if (!supportsHybridGroup(.client, .x25519_mlkem768)) {
        try testing.expectError(
            error.HybridGroupUnavailable,
            validateHybridGroups(.client, &.{.x25519_mlkem768}),
        );
    }
}

// draft-ietf-tls-mlkem §4.1 — standalone KEM capabilities follow the
// backend's ParameterSet support, and policy rejects other group families,
// duplicates, and groups the build cannot key.
test "standalone KEM capability and policy validation" {
    for (kem_groups) |group| {
        const supported = backend.supportsParameterSet(group.kemParameterSet().?);
        try testing.expectEqual(supported, supportsKemGroup(.client, group));
        try testing.expectEqual(supported, supportsKemGroup(.server, group));
        if (supported) {
            try validateKemGroups(.client, &.{group});
            try validateKemGroups(.server, &.{group});
        } else {
            try testing.expectError(error.KemGroupUnavailable, validateKemGroups(
                .client,
                &.{group},
            ));
        }
    }
    try testing.expect(!supportsKemGroup(.client, .x25519));
    try testing.expect(!supportsKemGroup(.server, .x25519_mlkem768));
    try testing.expectError(error.InvalidKemPolicy, validateKemGroups(.client, &.{.x25519}));
    try testing.expectError(
        error.InvalidKemPolicy,
        validateKemGroups(.server, &.{.x25519_mlkem768}),
    );
    try testing.expectError(
        error.InvalidKemPolicy,
        validateKemGroups(.client, &.{ .mlkem768, .mlkem768 }),
    );
}

// draft-ietf-tls-mlkem §4.1 — private client storage follows implemented
// standalone groups: two slots on every backend whether or not the build is
// approved-only, because FIPS 203 approves ML-KEM and native implements both
// parameter sets.
test "standalone KEM client slots track build support" {
    var expected: usize = 0;
    for (current.client_groups) |group| {
        if (group.kemParameterSet() != null) expected += 1;
    }
    try testing.expectEqual(expected, standalone_kem_slot_count);
    try testing.expectEqual(@as(usize, 2), standalone_kem_slot_count);
}

// draft-ietf-tls-mlkem §4.1 and FIPS 203 — approved-only rows carry the
// standalone groups, because the predicate answers about the primitive and
// FIPS 203 approves it. The RFC 10024 hybrids stay out: their composition is
// not an approved scheme.
test "approved capability rows carry standalone ML-KEM" {
    const caps = switch (active_backend) {
        .openssl, .@"openssl-approved" => openssl_approved,
        .@"aws-lc", .@"aws-lc-approved" => aws_lc_approved,
        .boringssl, .native => return error.SkipZigTest,
    };
    for (kem_groups) |group| {
        try testing.expect(backend.supportsParameterSet(group.kemParameterSet().?));
        try testing.expect(containsGroup(caps.client_groups, group));
        try testing.expect(containsGroup(caps.server_groups, group));
    }
    for (hybrid_groups) |group| {
        try testing.expect(!containsGroup(caps.client_groups, group));
        try testing.expect(!containsGroup(caps.server_groups, group));
    }
}

// RFC 10024 §2 — the shipped default offers a hybrid group wherever the
// backend implements one, and never advertises a group it cannot share.
test "recommended policy tracks the backend's hybrid capability" {
    try HybridPolicy.recommended.validate();
    const available = supportsHybridGroup(.client, .x25519_mlkem768) or
        supportsHybridGroup(.client, .secp256r1_mlkem768);
    try testing.expectEqual(available, HybridPolicy.recommended.supported_groups.len != 0);
    if (HybridPolicy.recommended.initial_key_share) |group| {
        try testing.expectEqual(group, HybridPolicy.recommended.supported_groups[0]);
        try testing.expect(supportsHybridGroup(.client, group));
    }
    const server_available = supportsHybridGroup(.server, .x25519_mlkem768) or
        supportsHybridGroup(.server, .secp256r1_mlkem768);
    try testing.expectEqual(server_available, recommended_server_groups.len != 0);
    if (recommended_server_groups.len != 0) {
        try validateHybridGroups(.server, recommended_server_groups);
        try testing.expectEqual(.x25519_mlkem768, recommended_server_groups[0]);
    }
}

// RFC 10024 §2 — X25519MLKEM768 leads every default where it exists; the
// approved-only row stays classical because it has no hybrid group.
test "default: recommended hybrid group is X25519MLKEM768" {
    if (approved_only) {
        try testing.expectEqual(0, HybridPolicy.recommended.supported_groups.len);
        try testing.expectEqual(0, recommended_server_groups.len);
        return;
    }
    try testing.expectEqual(.x25519_mlkem768, HybridPolicy.recommended.initial_key_share.?);
    try testing.expectEqual(
        .x25519_mlkem768,
        recommended_server_groups[0],
    );
}

test "requiresP384 identifies only P-384 hybrid policy" {
    try testing.expect(!requiresP384(&.{}));
    try testing.expect(!requiresP384(&.{.x25519_mlkem768}));
    try testing.expect(!requiresP384(&.{.secp256r1_mlkem768}));
    try testing.expect(requiresP384(&.{.secp384r1_mlkem1024}));
}

test "capability helpers recognize advertised algorithms" {
    for (cipher_suites) |suite| try testing.expect(supportsCipherSuite(suite));
    for (current.certificate_verify_schemes) |scheme| {
        try testing.expect(supportsCertificateVerifyScheme(scheme));
    }
}

// RFC 8446 §4.2.3 — Ed25519 CertificateVerify is available in every full
// profile and deliberately narrowed out of approved-only negotiation (#237).
test "Ed25519 CertificateVerify follows the approval policy" {
    if (approved_only) {
        try testing.expect(!supportsCertificateVerifyScheme(.ed25519));
    } else {
        try testing.expect(supportsCertificateVerifyScheme(.ed25519));
    }
}

test "approved: active capabilities follow the build policy" {
    if (approved_only) {
        try testing.expect(!supportsCipherSuite(.chacha20_poly1305_sha256));
    } else {
        try testing.expect(supportsCipherSuite(.chacha20_poly1305_sha256));
    }
}

test "capabilities are non-empty for the active backend" {
    try testing.expect(cipher_suites.len > 0);
    try testing.expect(supportsGroup(.client, .x25519) or
        supportsGroup(.client, .secp256r1));
    try testing.expect(supportsGroup(.server, .x25519) or
        supportsGroup(.server, .secp256r1));
    try testing.expect(current.certificate_verify_schemes.len > 0);
    try testing.expect(current.certificate_signature_schemes.len > 0);
}

test "client group capabilities match implemented client key-share plumbing" {
    try testing.expect(supportsGroup(.client, .x25519) or
        supportsGroup(.client, .secp256r1));
    if (active_backend == .native) try testing.expect(supportsGroup(.client, .x25519));
    try testing.expect(supportsGroup(.client, .secp256r1));
}

test "native capabilities include RSA-PSS and scope PKCS#1 RSA to verification" {
    if (active_backend != .native) return error.SkipZigTest;
    const pkcs1_schemes = [_]SignatureScheme{
        .rsa_pkcs1_sha256,
        .rsa_pkcs1_sha384,
        .rsa_pkcs1_sha512,
    };
    for (pkcs1_schemes) |scheme| {
        try testing.expect(std.mem.findScalar(
            SignatureScheme,
            current.certificate_signature_schemes,
            scheme,
        ) != null);
        try testing.expect(std.mem.findScalar(
            SignatureScheme,
            current.certificate_verify_schemes,
            scheme,
        ) == null);
    }
    const pss_schemes = [_]SignatureScheme{
        .rsa_pss_rsae_sha256,
        .rsa_pss_rsae_sha384,
        .rsa_pss_rsae_sha512,
    };
    for (pss_schemes) |scheme| {
        try testing.expect(std.mem.findScalar(
            SignatureScheme,
            current.certificate_verify_schemes,
            scheme,
        ) != null);
        try testing.expect(std.mem.findScalar(
            SignatureScheme,
            current.certificate_signature_schemes,
            scheme,
        ) != null);
    }
    try testing.expect(supportsGroup(.client, .x25519_mlkem768));
    try testing.expect(supportsGroup(.server, .x25519_mlkem768));
    try testing.expect(supportsGroup(.client, .secp256r1_mlkem768));
    try testing.expect(supportsGroup(.server, .secp256r1_mlkem768));
    try testing.expect(supportsGroup(.client, .secp384r1_mlkem1024));
    try testing.expect(supportsGroup(.server, .secp384r1_mlkem1024));
    try testing.expect(supportsGroup(.client, .mlkem768));
    try testing.expect(supportsGroup(.server, .mlkem768));
    try testing.expect(supportsGroup(.client, .mlkem1024));
    try testing.expect(supportsGroup(.server, .mlkem1024));
}

test "approved: chacha20_poly1305_sha256 excluded from the approved cipher_suites" {
    const suites = switch (active_backend) {
        .openssl, .@"openssl-approved" => openssl_approved.cipher_suites,
        .@"aws-lc", .@"aws-lc-approved" => aws_lc_approved.cipher_suites,
        .boringssl, .native => return error.SkipZigTest,
    };
    for (suites) |suite| try testing.expect(suite != .chacha20_poly1305_sha256);
}

// draft-ietf-tls-mldsa-06 §3 — every ML-DSA chain scheme this build lists is
// one the crypto seam can verify, and the list is empty where it cannot.
test "certificate chain schemes follow the ML-DSA seam" {
    inline for (.{ .mldsa44, .mldsa65, .mldsa87 }) |set| {
        const scheme = @field(SignatureScheme, @tagName(set));
        try testing.expectEqual(
            backend.mldsa.supports(set),
            supportsCertificateSignatureScheme(scheme),
        );
        try testing.expectEqual(
            backend.mldsa.supports(set),
            supportsCertificateVerifyScheme(scheme),
        );
    }
}

// RFC 8446 §4.2.3 — P-521/SHA-512 is advertised for CertificateVerify and
// certificate chains exactly where the active backend verifies it.
test "P-521/SHA-512 follows the backend capability" {
    try testing.expectEqual(
        p521_ecdsa_supported,
        supportsCertificateSignatureScheme(.ecdsa_secp521r1_sha512),
    );
    try testing.expectEqual(
        p521_ecdsa_supported,
        supportsCertificateVerifyScheme(.ecdsa_secp521r1_sha512),
    );
}

test "approved: x25519 excluded from the approved group capability" {
    const caps = switch (active_backend) {
        .openssl, .@"openssl-approved" => openssl_approved,
        .@"aws-lc", .@"aws-lc-approved" => aws_lc_approved,
        .boringssl, .native => return error.SkipZigTest,
    };
    try testing.expect(!containsGroup(caps.client_groups, .x25519));
    try testing.expect(!containsGroup(caps.server_groups, .x25519));
    try testing.expect(containsGroup(caps.client_groups, .secp256r1));
    try testing.expect(containsGroup(caps.server_groups, .secp256r1));
}

fn approvedCertSigSchemes(comptime family: @TypeOf(active_backend)) []const SignatureScheme {
    return switch (family) {
        .openssl => openssl_approved.certificate_signature_schemes,
        .@"aws-lc" => aws_lc_approved.certificate_signature_schemes,
        else => unreachable,
    };
}

test "approved: certificate_signature_schemes cover the FIPS 186-5 signature families" {
    const schemes = switch (active_backend) {
        .openssl, .@"openssl-approved" => approvedCertSigSchemes(.openssl),
        .@"aws-lc", .@"aws-lc-approved" => approvedCertSigSchemes(.@"aws-lc"),
        .boringssl, .native => return error.SkipZigTest,
    };
    // FIPS 186-5 approves RSASSA-PKCS1-v1_5, ECDSA, and EdDSA.
    try testing.expect(std.mem.findScalar(SignatureScheme, schemes, .rsa_pkcs1_sha256) != null);
    try testing.expect(std.mem.findScalar(
        SignatureScheme,
        schemes,
        .ecdsa_secp256r1_sha256,
    ) != null);
    try testing.expect(std.mem.findScalar(SignatureScheme, schemes, .ed25519) != null);
}

test "approved: hybrid groups disabled in the approved capability table" {
    const caps = switch (active_backend) {
        .openssl, .@"openssl-approved" => openssl_approved,
        .@"aws-lc", .@"aws-lc-approved" => aws_lc_approved,
        .boringssl, .native => return error.SkipZigTest,
    };
    for (hybrid_groups) |group| {
        try testing.expect(!containsGroup(caps.client_groups, group));
        try testing.expect(!containsGroup(caps.server_groups, group));
    }
}

test "approved: approved capabilities are a subset of the default capabilities" {
    const fips_caps = switch (active_backend) {
        .openssl, .@"openssl-approved" => openssl_approved,
        .@"aws-lc", .@"aws-lc-approved" => aws_lc_approved,
        .boringssl, .native => return error.SkipZigTest,
    };
    const base_caps = switch (active_backend) {
        .openssl, .@"openssl-approved" => openssl,
        .@"aws-lc", .@"aws-lc-approved" => aws_lc,
        .boringssl, .native => return error.SkipZigTest,
    };
    for (fips_caps.cipher_suites) |suite| {
        try testing.expect(std.mem.findScalar(
            CipherSuite,
            base_caps.cipher_suites,
            suite,
        ) != null);
    }
    for (fips_caps.certificate_verify_schemes) |scheme| {
        try testing.expect(std.mem.findScalar(
            SignatureScheme,
            base_caps.certificate_verify_schemes,
            scheme,
        ) != null);
    }
    for (fips_caps.certificate_signature_schemes) |scheme| {
        try testing.expect(std.mem.findScalar(
            SignatureScheme,
            base_caps.certificate_signature_schemes,
            scheme,
        ) != null);
    }
}
