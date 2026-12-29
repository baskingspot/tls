//! TLS 1.3 ClientHello handshake message encoding.
//!
//! RFC 8446 §4.1.2
//!
//! RFC 6066 §3 permits opaque inbound names. tls instead applies one
//! 1–253-octet HostName length policy to encoding, length preflight, and parsing.
//! A null server_name omits SNI. A present empty name is invalid.
//! Callers own DNS label validation and IDNA conversion.

const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const meta = std.meta;
const testing = std.testing;

const stdx = @import("stdx");
const buffer = stdx.buffer;

const alpn_mod = @import("alpn.zig");
const AlpnError = alpn_mod.Error;
const AlpnProtocols = alpn_mod.Protocols;
const capabilities = @import("capabilities.zig");
const supported_certificate_signature_schemes = capabilities.current.certificate_signature_schemes;
const cert_sig_scheme_count = supported_certificate_signature_schemes.len;
const supported_signature_schemes = capabilities.current.certificate_verify_schemes;
const sig_scheme_count = supported_signature_schemes.len;
const supported_cipher_suites = capabilities.current.cipher_suites;
const cipher_suite_count = supported_cipher_suites.len;
const CipherSuite = @import("cipher_suite.zig").CipherSuite;
const CompressionMethod = @import("compression_method.zig").CompressionMethod;
const ec_kex = @import("ec_kex.zig");
const p256 = ec_kex.p256;
const p384 = ec_kex.p384;
const extension_type = @import("extension_type.zig");
const ExtensionType = extension_type.ExtensionType;
const OfferedExtensions = extension_type.OfferedExtensions;
const fuzz_compat = @import("fuzz_compat.zig");
const handshake = @import("handshake.zig");
const kex = @import("kex.zig");
const NamedGroup = kex.NamedGroup;
const memx = @import("memx.zig");
const ProtocolVersion = @import("protocol_version.zig").ProtocolVersion;
const Random = @import("random.zig").Random;
const SignatureScheme = @import("signature_scheme.zig").SignatureScheme;
const wire = @import("wire.zig");
const x25519 = @import("x25519.zig");

/// RFC 8446 §4.1.2 — legacy_version is frozen at TLS 1.2.
const legacy_version: ProtocolVersion = .tls_1_2;

const handshake_header_len = 4;
const ext_header_len = 2 + 2; // extension type + data length field
const record_size_limit_ext_len: usize = ext_header_len + 2;
const min_record_size_limit = 64;
const x25519_key_share_len: usize = 2 + 2 + x25519.public_length;
const p256_key_share_len: usize = 2 + 2 + p256.public_length;
const p384_key_share_len: usize = 2 + 2 + p384.public_length;
const ServerNameError = error{ InvalidServerName, ServerNameTooLong };

/// RFC 1035 §2.3.4 — a 255-octet DNS wire name permits 253 presentation octets.
pub const max_server_name_len: usize = 253;

const SniNameType = enum(u8) {
    host_name = 0,
    _,
};

const sni_overhead = 2 + 1 + 2; // ServerNameList length + NameType + name length field

fn bodyFixedLen(cipher_count: usize) usize {
    return 2 + // legacy_version
        32 + // random
        1 + // legacy_session_id length
        2 + cipher_count * 2 + // cipher_suites
        2 + // legacy_compression_methods
        2; // extensions length
}

const ext_supported_versions_len = ext_header_len + 1 + 2;
/// psk_key_exchange_modes (RFC 8446 §4.2.9): ext header + 1-byte list len +
/// 1-byte mode (psk_dhe_ke). Always advertised so the client can receive
/// NewSessionTickets.
const ext_psk_kem_len = ext_header_len + 1 + 1;
const ext_sig_algs_len = ext_header_len + 2 + sig_scheme_count * 2;
const ext_sig_algs_cert_len = ext_header_len + 2 + cert_sig_scheme_count * 2;
/// X25519 is the default first-flight group. An approved-only build does not
/// advertise it (FIPS 140-3 IG: Curve25519 is not approved for key agreement),
/// so P-256 carries the first flight there.
const include_x25519: bool = capabilities.supportsGroup(.client, .x25519);

/// The group this encoder's classical first flight carries: X25519 by
/// default, P-256 in an
/// approved-only build, which does not advertise X25519.
const first_flight_group: NamedGroup = if (include_x25519) .x25519 else .secp256r1;

/// P-256 key the layout tests use when P-256 carries the first flight.
/// Whether the ClientHello offers 0-RTT early data (RFC 8446 §4.2.10). An
/// offering ClientHello carries an empty `early_data` extension and is only
/// valid alongside `pre_shared_key`.
pub const EarlyDataOffer = enum { none, offer };

/// PskKeyExchangeMode (RFC 8446 §4.2.9).
pub const PskKeyExchangeMode = enum(u8) {
    psk_ke = 0,
    psk_dhe_ke = 1,
};

/// A hybrid or standalone KEM key_share for the ClientHello.
pub const KemShare = struct {
    group: NamedGroup,
    data: []const u8,
};

fn findKemShare(shares: []const KemShare, group: NamedGroup) ?KemShare {
    for (shares) |share| {
        if (share.group == group) return share;
    }
    return null;
}

/// P-256 key the layout tests use when P-256 carries the first flight.
fn testP256PublicKey() !p256.PublicKey {
    const seed: [32]u8 = @splat(0x42);
    return (try p256.KeyPair.generateDeterministic(.init(seed))).public_key;
}

/// An all-zero P-256 key with the uncompressed SEC1 prefix, for the layout
/// tests that only exercise the framing of a 65-byte share.
fn uncompressedP256ForTest() p256.PublicKey {
    var key: p256.PublicKey = .init(@splat(0));
    key.data[0] = 0x04;
    return key;
}

/// Params for the layout tests, carrying whichever group this build
/// advertises as the first flight so the same assertions run under both
/// profiles.
fn paramsForTest(
    random: Random,
    key: x25519.PublicKey,
    server_name: ?[]const u8,
    alpn_protocols: AlpnProtocols,
) !EncodeParams {
    return .{
        .random = random,
        .public_key = key,
        .public_key_p256 = if (comptime include_x25519) null else try testP256PublicKey(),
        .server_name = server_name,
        .alpn_protocols = alpn_protocols,
    };
}

/// ClientHello for the layout tests, built from `paramsForTest`.
fn encodeForTest(
    out: []u8,
    random: Random,
    key: x25519.PublicKey,
    server_name: ?[]const u8,
    alpn_protocols: AlpnProtocols,
) ![]u8 {
    return encode(out, try paramsForTest(random, key, server_name, alpn_protocols));
}

fn approvedCipherSuite(suite: CipherSuite) bool {
    for (supported_cipher_suites) |advertised| {
        if (advertised == suite) return true;
    }
    return false;
}

pub const Protocols = AlpnProtocols;

/// `encodedLen` for the message `encodeForTest` produces.
fn encodedLenForTest(server_name: ?[]const u8, alpn_protocols: AlpnProtocols) !usize {
    return encodedLen(try paramsForTest(.zero, .zero, server_name, alpn_protocols));
}

comptime {
    assert(include_x25519 or capabilities.supportsGroup(.client, .secp256r1));
}

fn alpnExtDataLen(protocols: AlpnProtocols) AlpnError!u16 {
    var list_len: usize = 0;
    for (protocols) |protocol| {
        if (protocol.len == 0) return error.EmptyAlpnProtocol;
        if (protocol.len > 255) return error.AlpnProtocolTooLong;
        list_len += 1 + protocol.len;
    }
    if (list_len > std.math.maxInt(u16) - 2) return error.TooManyAlpnBytes;
    return @intCast(2 + list_len);
}

fn alpnExtLen(protocols: AlpnProtocols) AlpnError!usize {
    const data_len: usize = try alpnExtDataLen(protocols);
    return ext_header_len + data_len;
}

fn validateServerNameLen(name: []const u8) ServerNameError!void {
    if (name.len == 0) return error.InvalidServerName;
    if (name.len > max_server_name_len) return error.ServerNameTooLong;
}

fn sniExtLen(name: []const u8) ServerNameError!u16 {
    try validateServerNameLen(name);
    return ext_header_len + sni_overhead + @as(u16, @intCast(name.len));
}

fn groupCount(
    include_p256: bool,
    include_p384: bool,
    kem_groups: []const NamedGroup,
    hybrid_groups: []const NamedGroup,
) usize {
    return @as(usize, @intFromBool(include_x25519)) +
        @as(usize, @intFromBool(include_p256)) +
        @as(usize, @intFromBool(include_p384)) + kem_groups.len + hybrid_groups.len;
}

fn keySharesLen(
    include_p256: bool,
    include_p384: bool,
    kem_shares: []const KemShare,
    hybrid: ?KemShare,
) usize {
    var len: usize = (if (include_x25519) x25519_key_share_len else 0) +
        (if (include_p256) p256_key_share_len else 0) +
        (if (include_p384) p384_key_share_len else 0) +
        (if (hybrid) |share| 2 + 2 + share.data.len else 0);
    for (kem_shares) |share| len += 2 + 2 + share.data.len;
    return len;
}

/// Errors from the extensions block length arithmetic. Every encoder's public
/// error set carries these names, so `try` narrows without a mapping.
const ExtensionsLenError = error{
    ExtensionTooLong,
    InvalidServerName,
    ServerNameTooLong,
    TooManyAlpnBytes,
    EmptyAlpnProtocol,
    AlpnProtocolTooLong,
};

/// Extensions block length for the shared extension set: server_name, ALPN,
/// supported_versions, supported_groups, signature_algorithms and its _cert
/// twin, psk_key_exchange_modes, and key_share. Caller-supplied extensions are
/// counted by each caller, because each flight frames them in a different
/// position relative to pre_shared_key.
fn shareEntryLen(group: NamedGroup, params: EncodeParams) usize {
    const data_len: usize = switch (group) {
        .x25519 => x25519.public_length,
        .secp256r1 => p256.public_length,
        .secp384r1 => p384.public_length,
        .mlkem768, .mlkem1024 => blk: {
            const share = findKemShare(params.kem_shares, group) orelse return 0;
            break :blk share.data.len;
        },
        .x25519_mlkem768, .secp256r1_mlkem768, .secp384r1_mlkem1024 => blk: {
            const share = params.hybrid_share orelse return 0;
            break :blk share.data.len;
        },
        else => 0,
    };
    return 2 + 2 + data_len;
}

fn baseExtensionsLen(
    params: EncodeParams,
) ExtensionsLenError!u16 {
    const server_name = params.server_name;
    const alpn_protocols = params.alpn_protocols;
    const include_p256 = params.public_key_p256 != null;
    const include_p384 = params.public_key_p384 != null;
    const sni: usize = if (server_name) |n| try sniExtLen(n) else 0;
    const alpn: usize = if (alpn_protocols.len == 0) 0 else try alpnExtLen(alpn_protocols);
    const groups_len: usize = if (params.advertised_groups) |groups|
        2 + groups.len * 2
    else
        2 + groupCount(
            include_p256,
            include_p384,
            params.kem_groups,
            params.hybrid_groups,
        ) * 2;
    const shares_len: usize = if (params.key_share_groups) |groups| blk: {
        var total: usize = 2;
        for (groups) |group| total += shareEntryLen(group, params);
        break :blk total;
    } else if (params.advertised_groups) |groups| blk: {
        // Shares follow the advertised list unless the caller trims them
        // further: one entry per advertised group this flight can key.
        var total: usize = 2;
        for (groups) |group| {
            if (isKeyable(group, params)) total += shareEntryLen(group, params);
        }
        break :blk total;
    } else 2 + keySharesLen(
        include_p256,
        include_p384,
        params.kem_shares,
        params.hybrid_share,
    );
    const total: usize = sni +
        alpn +
        ext_supported_versions_len +
        ext_header_len + groups_len +
        ext_sig_algs_len +
        ext_sig_algs_cert_len +
        ext_psk_kem_len +
        ext_header_len + shares_len;
    if (total > std.math.maxInt(u16)) return error.ExtensionTooLong;
    return @intCast(total);
}

/// Everything `encodedLen`, `encode`, and `encodeWithPsk` read. The defaults
/// describe the smallest first flight: one X25519 key share, no SNI, no ALPN,
/// no hybrid group, and no caller-supplied extension.
// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one knob
pub const EncodeParams = struct {
    random: Random,
    /// Cipher suites offered in this flight, in order. The default is the
    /// build's capability table; an override must be non-empty and every entry
    /// must be one this build implements.
    cipher_suites: []const CipherSuite = supported_cipher_suites,
    /// The X25519 share. Emitted only when this build advertises X25519, so an
    /// approved-only build needs `public_key_p256` to carry the first flight.
    public_key: x25519.PublicKey,
    public_key_p256: ?p256.PublicKey = null,
    public_key_p384: ?p384.PublicKey = null,
    /// Absent omits the server_name extension; a present but empty or
    /// over-long name is an error (RFC 6066 §3, RFC 1035 §2.3.4).
    server_name: ?[]const u8 = null,
    alpn_protocols: AlpnProtocols = &.{},
    /// RFC 10024 §4.1 groups advertised in supported_groups. A group listed
    /// without a matching `hybrid_share` is advertised but not keyed, which is
    /// how a HelloRetryRequest is provoked.
    hybrid_groups: []const NamedGroup = &.{},
    hybrid_share: ?KemShare = null,
    /// draft-ietf-tls-mlkem §4.1 standalone groups and their client `pk`
    /// shares. A listed group without a share is advertised for HRR.
    kem_groups: []const NamedGroup = &.{},
    kem_shares: []const KemShare = &.{},
    /// Replaces supported_groups, in order. Null keeps the hybrid groups and
    /// every present keypair. Every `key_share_groups` entry must appear here.
    advertised_groups: ?[]const NamedGroup = null,
    /// Replaces the first flight's key_share entries only, in order. Null
    /// shares one entry per advertised group this flight can key.
    key_share_groups: ?[]const NamedGroup = null,
    /// RFC 8449 §4 — the largest TLSInnerPlaintext this client can receive.
    record_size_limit: ?u16 = null,
    /// Extensions the engine frames verbatim after its own. `pre_shared_key`
    /// stays reserved so a PSK handshake can still append it last
    /// (RFC 8446 §4.2.11).
    extra_extensions: []const extension_type.ExtraExtension = &.{},
};

/// Errors from `encodedLen` and `encode`. Enumerated rather than composed from
/// the contributing modules so a new backend or extension error is a compile
/// error here instead of a silent widening of the public surface.
pub const EncodeError = error{
    BufferTooShort,
    EmptyAdvertisedGroups,
    EmptyKeyShareGroups,
    UnsupportedGroup,
    /// The cipher-suite list is empty or names a suite this build does not
    /// implement.
    EmptyCipherSuites,
    UnsupportedCipherSuite,
    /// Server name policy (RFC 6066 §3, RFC 1035 §2.3.4).
    InvalidServerName,
    ServerNameTooLong,
    ExtensionTooLong,
    /// Caller-supplied extension policy (RFC 8446 §4.2).
    ReservedExtension,
    DuplicateExtension,
    /// ALPN ProtocolNameList policy (RFC 7301 §3.1).
    TooManyAlpnBytes,
    EmptyAlpnProtocol,
    AlpnProtocolTooLong,
    /// RFC 10024 hybrid policy, or a group this backend identity prohibits.
    InvalidHybridPolicy,
    HybridGroupUnavailable,
    /// Standalone ML-KEM policy, or a group this backend cannot key.
    InvalidKemPolicy,
    KemGroupUnavailable,
    /// RFC 8449 §4 — RecordSizeLimit is at least 64.
    RecordSizeLimitTooSmall,
};

/// Reject the caller's configuration before any size arithmetic runs, so
/// `encodedLen` and `encode` agree on every rejection.
const CipherSuiteListError = error{ EmptyCipherSuites, UnsupportedCipherSuite };

fn validateCipherSuites(suites: []const CipherSuite) CipherSuiteListError!void {
    if (suites.len == 0) return error.EmptyCipherSuites;
    for (suites) |suite| {
        if (mem.findScalar(CipherSuite, supported_cipher_suites, suite) == null)
            return error.UnsupportedCipherSuite;
    }
}

/// Whether this flight advertises `group` under the active supported_groups
/// list: the caller's override when present, otherwise the default set.
fn effectiveAdvertisedContains(params: EncodeParams, group: NamedGroup) bool {
    if (params.advertised_groups) |groups| {
        return mem.findScalar(NamedGroup, groups, group) != null;
    }
    return switch (group) {
        .x25519 => include_x25519,
        .secp256r1 => params.public_key_p256 != null,
        .secp384r1 => params.public_key_p384 != null,
        .mlkem768, .mlkem1024 => mem.findScalar(
            NamedGroup,
            params.kem_groups,
            group,
        ) != null,
        .x25519_mlkem768,
        .secp256r1_mlkem768,
        .secp384r1_mlkem1024,
        => mem.findScalar(NamedGroup, params.hybrid_groups, group) != null,
        else => false,
    };
}

/// Whether this flight carries a key for `group`. The advertised list decides
/// what is offered; a share also needs material for that group.
fn isKeyable(group: NamedGroup, params: EncodeParams) bool {
    return switch (group) {
        .x25519 => include_x25519,
        .secp256r1 => params.public_key_p256 != null,
        .secp384r1 => params.public_key_p384 != null,
        .mlkem768, .mlkem1024 => findKemShare(params.kem_shares, group) != null,
        .x25519_mlkem768,
        .secp256r1_mlkem768,
        .secp384r1_mlkem1024,
        => blk: {
            const share = params.hybrid_share orelse break :blk false;
            break :blk share.group == group;
        },
        else => false,
    };
}

fn validateAdvertisedGroups(params: EncodeParams, groups: []const NamedGroup) EncodeError!void {
    if (groups.len == 0) return error.EmptyAdvertisedGroups;
    for (groups, 0..) |group, index| {
        if (mem.findScalar(NamedGroup, groups[0..index], group) != null)
            return error.InvalidHybridPolicy;
        switch (group) {
            .x25519 => if (!include_x25519) return error.UnsupportedGroup,
            .secp256r1 => {},
            .secp384r1 => if (params.public_key_p384 == null)
                return error.UnsupportedGroup,
            .mlkem768, .mlkem1024 => {
                if (mem.findScalar(NamedGroup, params.kem_groups, group) == null)
                    return error.InvalidKemPolicy;
            },
            .x25519_mlkem768, .secp256r1_mlkem768, .secp384r1_mlkem1024 => {
                if (mem.findScalar(NamedGroup, params.hybrid_groups, group) == null)
                    return error.InvalidHybridPolicy;
            },
            else => return error.UnsupportedGroup,
        }
    }
}

fn validateShareGroups(params: EncodeParams, groups: []const NamedGroup) EncodeError!void {
    if (groups.len == 0) return error.EmptyKeyShareGroups;
    var hybrid_count: usize = 0;
    for (groups, 0..) |group, index| {
        if (mem.findScalar(NamedGroup, groups[0..index], group) != null)
            return error.InvalidHybridPolicy;
        if (!effectiveAdvertisedContains(params, group)) return error.UnsupportedGroup;
        switch (group) {
            .x25519 => if (!include_x25519) return error.UnsupportedGroup,
            .secp256r1 => if (params.public_key_p256 == null)
                return error.UnsupportedGroup,
            .secp384r1 => if (params.public_key_p384 == null)
                return error.UnsupportedGroup,
            .mlkem768, .mlkem1024 => {
                if (findKemShare(params.kem_shares, group) == null)
                    return error.InvalidKemPolicy;
            },
            .x25519_mlkem768, .secp256r1_mlkem768, .secp384r1_mlkem1024 => {
                hybrid_count += 1;
                if (hybrid_count > 1) return error.InvalidHybridPolicy;
                const share = params.hybrid_share orelse
                    return error.InvalidHybridPolicy;
                if (share.group != group) return error.InvalidHybridPolicy;
            },
            else => return error.UnsupportedGroup,
        }
    }
}

fn validateEncodeParams(params: EncodeParams) EncodeError!void {
    try validateCipherSuites(params.cipher_suites);
    try validateHybridGroups(params.hybrid_groups, params.hybrid_share);
    try validateKemShares(params.kem_groups, params.kem_shares);
    if (params.advertised_groups) |groups| try validateAdvertisedGroups(params, groups);
    if (params.key_share_groups) |groups| try validateShareGroups(params, groups);
    if (params.hybrid_share) |share| {
        if (!effectiveAdvertisedContains(params, share.group))
            return error.InvalidHybridPolicy;
    }
    try extension_type.validateExtraExtensions(params.extra_extensions);
    if (params.record_size_limit) |limit| {
        if (limit < min_record_size_limit) return error.RecordSizeLimitTooSmall;
    }
}

/// Extensions block length for `params`, including the caller's extras.
fn encodeExtLen(params: EncodeParams) EncodeError!u16 {
    try validateEncodeParams(params);
    const total: usize = try baseExtensionsLen(params) +
        (if (params.record_size_limit != null) record_size_limit_ext_len else 0) +
        try extension_type.extraExtensionsLen(params.extra_extensions);
    if (total > std.math.maxInt(u16)) return error.ExtensionTooLong;
    return @intCast(total);
}

/// Wire size of the ClientHello `encode` produces for `params`. Preflight with
/// this rather than trusting a buffer size: every rejection `encode` reports
/// for the same params is reported here first.
pub fn encodedLen(params: EncodeParams) EncodeError!usize {
    return handshake_header_len + bodyFixedLen(params.cipher_suites.len) + try encodeExtLen(params);
}

/// Handshake header plus the fixed ClientHello body fields, through the
/// extensions-length field. RFC 8446 §4.1.2.
fn writePrologue(
    w: *wire.Writer,
    random: Random,
    cipher_suites: []const CipherSuite,
    ext_len: u16,
) void {
    w.appendAssumeCapacity(handshake.Type, .client_hello);
    w.appendAssumeCapacity(u24, @intCast(bodyFixedLen(cipher_suites.len) + ext_len));
    w.appendAssumeCapacity(ProtocolVersion, legacy_version);
    w.appendSliceAssumeCapacity(&random.data);
    w.appendAssumeCapacity(u8, 0x00); // legacy_session_id: empty
    w.appendAssumeCapacity(u16, @intCast(cipher_suites.len * 2));
    for (cipher_suites) |cs| w.appendAssumeCapacity(CipherSuite, cs);
    w.appendAssumeCapacity(u8, 0x01); // legacy_compression_methods length
    w.appendAssumeCapacity(CompressionMethod, .no_compression);
    w.appendAssumeCapacity(u16, ext_len);
}

/// server_name (RFC 6066 §3) then application_layer_protocol_negotiation
/// (RFC 7301 §3.1), in the order every ClientHello emits them.
fn writeNameAndAlpn(
    w: *wire.Writer,
    server_name: ?[]const u8,
    alpn_protocols: AlpnProtocols,
) AlpnError!void {
    if (server_name) |name| {
        const name_len: u16 = @intCast(name.len);
        const entry_len: u16 = 1 + 2 + name_len; // NameType, length field, name
        w.appendAssumeCapacity(ExtensionType, .server_name);
        w.appendAssumeCapacity(u16, 2 + entry_len); // ServerNameList length field
        w.appendAssumeCapacity(u16, entry_len);
        w.appendAssumeCapacity(SniNameType, .host_name);
        w.appendAssumeCapacity(u16, name_len);
        w.appendSliceAssumeCapacity(name);
    }
    if (alpn_protocols.len == 0) return;
    const ext_data_len = try alpnExtDataLen(alpn_protocols);
    w.appendAssumeCapacity(ExtensionType, .alpn);
    w.appendAssumeCapacity(u16, ext_data_len);
    w.appendAssumeCapacity(u16, ext_data_len - 2);
    for (alpn_protocols) |protocol| {
        w.appendAssumeCapacity(u8, @intCast(protocol.len));
        w.appendSliceAssumeCapacity(protocol);
    }
}

/// supported_versions (RFC 8446 §4.2.1). TLS 1.3 only, matching the frozen
/// legacy_version.
fn writeSupportedVersions(w: *wire.Writer) void {
    w.appendAssumeCapacity(ExtensionType, .supported_versions);
    w.appendAssumeCapacity(u16, 3);
    w.appendAssumeCapacity(u8, 0x02); // versions list length
    w.appendAssumeCapacity(ProtocolVersion, .tls_1_3);
}

/// supported_groups (RFC 8446 §4.2.7). Standalone KEM groups lead when
/// configured, followed by hybrids and classical groups. A server that breaks
/// ties by client order reaches post-quantum key exchange before X25519.
/// X25519 follows where this build advertises it; an approved-only build drops
/// it and lets P-256 lead the classical portion.
fn writeSupportedGroups(
    w: *wire.Writer,
    include_p256: bool,
    include_p384: bool,
    kem_groups: []const NamedGroup,
    hybrid_groups: []const NamedGroup,
) void {
    const count = groupCount(include_p256, include_p384, kem_groups, hybrid_groups);
    w.appendAssumeCapacity(ExtensionType, .supported_groups);
    w.appendAssumeCapacity(u16, @intCast(2 + count * 2));
    w.appendAssumeCapacity(u16, @intCast(count * 2));
    for (kem_groups) |group| w.appendAssumeCapacity(NamedGroup, group);
    for (hybrid_groups) |group| w.appendAssumeCapacity(NamedGroup, group);
    if (comptime include_x25519) w.appendAssumeCapacity(NamedGroup, .x25519);
    if (include_p256) w.appendAssumeCapacity(NamedGroup, .secp256r1);
    if (include_p384) w.appendAssumeCapacity(NamedGroup, .secp384r1);
}

/// signature_algorithms and signature_algorithms_cert (RFC 8446 §4.2.3), both
/// taken from this build's capability table so the peer sees one source.
fn writeSignatureAlgorithms(w: *wire.Writer) void {
    w.appendAssumeCapacity(ExtensionType, .signature_algorithms);
    w.appendAssumeCapacity(u16, 2 + sig_scheme_count * 2);
    w.appendAssumeCapacity(u16, sig_scheme_count * 2);
    inline for (supported_signature_schemes) |s| {
        w.appendAssumeCapacity(SignatureScheme, s);
    }
    w.appendAssumeCapacity(ExtensionType, .signature_algorithms_cert);
    w.appendAssumeCapacity(u16, 2 + cert_sig_scheme_count * 2);
    w.appendAssumeCapacity(u16, cert_sig_scheme_count * 2);
    inline for (supported_certificate_signature_schemes) |s| {
        w.appendAssumeCapacity(SignatureScheme, s);
    }
}

/// psk_key_exchange_modes (RFC 8446 §4.2.9) with a single mode. Present in
/// every ClientHello so the server may issue NewSessionTickets.
fn writePskKeyExchangeModes(w: *wire.Writer, mode: PskKeyExchangeMode) void {
    w.appendAssumeCapacity(ExtensionType, .psk_key_exchange_modes);
    w.appendAssumeCapacity(u16, 2);
    w.appendAssumeCapacity(u8, 1);
    w.appendAssumeCapacity(PskKeyExchangeMode, mode);
}

/// key_share (RFC 8446 §4.2.8) with one KeyShareEntry per supplied key, in
/// the same order as supported_groups: standalone KEM shares, then hybrid.
fn writeKeyShares(
    w: *wire.Writer,
    public_key: x25519.PublicKey,
    public_key_p256: ?p256.PublicKey,
    public_key_p384: ?p384.PublicKey,
    kem_groups: []const NamedGroup,
    kem_shares: []const KemShare,
    hybrid_share: ?KemShare,
) void {
    const shares_len = keySharesLen(
        public_key_p256 != null,
        public_key_p384 != null,
        kem_shares,
        hybrid_share,
    );
    w.appendAssumeCapacity(ExtensionType, .key_share);
    w.appendAssumeCapacity(u16, @intCast(2 + shares_len));
    w.appendAssumeCapacity(u16, @intCast(shares_len));
    // RFC 8446 §4.2.8 — key_share is an ordered subset of supported_groups.
    for (kem_groups) |group| {
        const share = findKemShare(kem_shares, group) orelse continue;
        w.appendAssumeCapacity(NamedGroup, share.group);
        w.appendAssumeCapacity(u16, @intCast(share.data.len));
        w.appendSliceAssumeCapacity(share.data);
    }
    if (hybrid_share) |share| {
        w.appendAssumeCapacity(NamedGroup, share.group);
        w.appendAssumeCapacity(u16, @intCast(share.data.len));
        w.appendSliceAssumeCapacity(share.data);
    }
    if (comptime include_x25519) {
        w.appendAssumeCapacity(NamedGroup, .x25519);
        w.appendAssumeCapacity(u16, x25519.public_length); // key_exchange length
        w.appendSliceAssumeCapacity(&public_key.data);
    }
    if (public_key_p256) |key| {
        w.appendAssumeCapacity(NamedGroup, .secp256r1);
        w.appendAssumeCapacity(u16, p256.public_length); // key_exchange length
        w.appendSliceAssumeCapacity(&key.data);
    }
    if (public_key_p384) |key| {
        w.appendAssumeCapacity(NamedGroup, .secp384r1);
        w.appendAssumeCapacity(u16, p384.public_length); // key_exchange length
        w.appendSliceAssumeCapacity(&key.data);
    }
}

/// RFC 8449 §4 — a two-byte RecordSizeLimit in extension_data.
fn writeRecordSizeLimit(w: *wire.Writer, limit: ?u16) void {
    const value = limit orelse return;
    w.appendAssumeCapacity(ExtensionType, .record_size_limit);
    w.appendAssumeCapacity(u16, 2);
    w.appendAssumeCapacity(u16, value);
}

fn writeSupportedGroupsOverride(w: *wire.Writer, groups: []const NamedGroup) void {
    w.appendAssumeCapacity(ExtensionType, .supported_groups);
    w.appendAssumeCapacity(u16, @intCast(2 + groups.len * 2));
    w.appendAssumeCapacity(u16, @intCast(groups.len * 2));
    for (groups) |group| w.appendAssumeCapacity(NamedGroup, group);
}

fn writeShareEntry(w: *wire.Writer, group: NamedGroup, params: EncodeParams) void {
    w.appendAssumeCapacity(NamedGroup, group);
    switch (group) {
        .x25519 => {
            w.appendAssumeCapacity(u16, x25519.public_length);
            w.appendSliceAssumeCapacity(&params.public_key.data);
        },
        .secp256r1 => {
            w.appendAssumeCapacity(u16, p256.public_length);
            w.appendSliceAssumeCapacity(&params.public_key_p256.?.data);
        },
        .secp384r1 => {
            w.appendAssumeCapacity(u16, p384.public_length);
            w.appendSliceAssumeCapacity(&params.public_key_p384.?.data);
        },
        .mlkem768, .mlkem1024 => {
            const share = findKemShare(params.kem_shares, group).?;
            w.appendAssumeCapacity(u16, @intCast(share.data.len));
            w.appendSliceAssumeCapacity(share.data);
        },
        else => {
            const share = params.hybrid_share.?;
            w.appendAssumeCapacity(u16, @intCast(share.data.len));
            w.appendSliceAssumeCapacity(share.data);
        },
    }
}

fn writeKeySharesFromGroups(
    w: *wire.Writer,
    groups: []const NamedGroup,
    params: EncodeParams,
    keyable_only: bool,
) void {
    var entries_len: usize = 0;
    for (groups) |group| {
        if (!keyable_only or isKeyable(group, params))
            entries_len += shareEntryLen(group, params);
    }
    w.appendAssumeCapacity(ExtensionType, .key_share);
    w.appendAssumeCapacity(u16, @intCast(2 + entries_len));
    w.appendAssumeCapacity(u16, @intCast(entries_len));
    for (groups) |group| {
        if (!keyable_only or isKeyable(group, params))
            writeShareEntry(w, group, params);
    }
}

fn writeKeySharesOverride(
    w: *wire.Writer,
    groups: []const NamedGroup,
    params: EncodeParams,
) void {
    writeKeySharesFromGroups(w, groups, params, false);
}

/// Shares follow the advertised list unless the caller trims them further.
fn writeKeySharesFromAdvertised(
    w: *wire.Writer,
    groups: []const NamedGroup,
    params: EncodeParams,
) void {
    writeKeySharesFromGroups(w, groups, params, true);
}

/// Caller-supplied extensions, verbatim and last. `pre_shared_key` is reserved
/// by `validateExtraExtensions`, so appending here keeps it free to be patched
/// in afterwards (RFC 8446 §4.2.11).
fn writeExtras(w: *wire.Writer, extras: []const extension_type.ExtraExtension) void {
    for (extras) |extra| {
        w.appendAssumeCapacity(u16, extra.extension_type);
        w.appendAssumeCapacity(u16, @intCast(extra.data.len));
        w.appendSliceAssumeCapacity(extra.data);
    }
}

/// Encode a ClientHello handshake message into `out`.
///
/// Returns the written slice. Feed it into the transcript hash before wrapping
/// it in a TLS record: the transcript covers the handshake header plus body,
/// not the outer record header.
///
/// RFC 8446 §4.1.2
pub fn encode(out: []u8, params: EncodeParams) EncodeError![]u8 {
    const ext_len = try encodeExtLen(params);
    const encoded_len = handshake_header_len + bodyFixedLen(params.cipher_suites.len) + ext_len;
    if (out.len < encoded_len) return error.BufferTooShort;

    var w: wire.Writer = .init(out);
    writePrologue(&w, params.random, params.cipher_suites, ext_len);
    try writeNameAndAlpn(&w, params.server_name, params.alpn_protocols);
    writeSupportedVersions(&w);
    if (params.advertised_groups) |groups| {
        writeSupportedGroupsOverride(&w, groups);
    } else {
        writeSupportedGroups(
            &w,
            params.public_key_p256 != null,
            params.public_key_p384 != null,
            params.kem_groups,
            params.hybrid_groups,
        );
    }
    writeSignatureAlgorithms(&w);
    writePskKeyExchangeModes(&w, .psk_dhe_ke);
    if (params.key_share_groups) |groups| {
        writeKeySharesOverride(&w, groups, params);
    } else if (params.advertised_groups) |groups| {
        writeKeySharesFromAdvertised(&w, groups, params);
    } else {
        writeKeyShares(
            &w,
            params.public_key,
            params.public_key_p256,
            params.public_key_p384,
            params.kem_groups,
            params.kem_shares,
            params.hybrid_share,
        );
    }
    writeRecordSizeLimit(&w, params.record_size_limit);
    writeExtras(&w, params.extra_extensions);
    return w.buffered();
}

/// Errors from `encodeRetry`.
pub const RetryEncodeError = error{
    BufferTooShort,
    EmptyAdvertisedGroups,
    EmptyKeyShareGroups,
    EmptyCipherSuites,
    UnsupportedCipherSuite,
    InvalidServerName,
    ServerNameTooLong,
    IdentityTooLong,
    InvalidBinderLength,
    ExtensionTooLong,
    ReservedExtension,
    DuplicateExtension,
    /// `selected_group` is one the caller gave no key for, or the hybrid
    /// policy does not carry a share for it.
    UnsupportedGroup,
    TooManyAlpnBytes,
    EmptyAlpnProtocol,
    AlpnProtocolTooLong,
    InvalidHybridPolicy,
    HybridGroupUnavailable,
    InvalidKemPolicy,
    KemGroupUnavailable,
    RecordSizeLimitTooSmall,
};

/// PSK fields retained when constructing ClientHello2 after HRR. The binder is
/// emitted as zeroes for the caller to patch through `PskEncodeResult`.
pub const RetryPsk = struct {
    identity: []const u8,
    obfuscated_ticket_age: u32,
    binder_len: u8,
    mode: PskKeyExchangeMode,
};

/// Compute the key_share extension body length for a single selected group.
fn singleKeyShareLen(
    selected_group: NamedGroup,
    hybrid_share: ?KemShare,
    kem_share: ?KemShare,
) RetryEncodeError!usize {
    return switch (selected_group) {
        .x25519 => 2 + 2 + x25519.public_length,
        .secp256r1 => 2 + 2 + p256.public_length,
        .secp384r1 => 2 + 2 + p384.public_length,
        .mlkem768, .mlkem1024 => {
            const share = kem_share orelse return error.InvalidKemPolicy;
            if (share.group != selected_group or
                share.data.len != selected_group.publicKeyLen().?)
            {
                return error.InvalidKemPolicy;
            }
            return 2 + 2 + share.data.len;
        },
        .x25519_mlkem768,
        .secp256r1_mlkem768,
        .secp384r1_mlkem1024,
        => {
            const share = hybrid_share orelse return error.InvalidHybridPolicy;
            if (share.group != selected_group or
                share.data.len != selected_group.publicKeyLen().?)
            {
                return error.InvalidHybridPolicy;
            }
            return 2 + 2 + share.data.len;
        },
        else => return error.UnsupportedGroup,
    };
}

/// Everything `encodeRetry` reads. `selected_group`'s key from this struct is
/// the one emitted in key_share; the other keys stay out of ClientHello2.
// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one knob
pub const RetryParams = struct {
    random: Random,
    /// ClientHello2 must offer the same cipher suites as ClientHello1
    /// (RFC 8446 §4.1.4).
    cipher_suites: []const CipherSuite = supported_cipher_suites,
    /// The client's existing ephemeral keys. RFC 8446 §4.1.4 does not require
    /// a fresh key for the selected group, so the matching one is reused.
    x25519_public_key: x25519.PublicKey,
    p256_public_key: p256.PublicKey,
    p384_public_key: ?p384.PublicKey = null,
    selected_group: NamedGroup,
    /// Echoed verbatim from the HelloRetryRequest (RFC 8446 §4.2.2).
    cookie: ?[]const u8 = null,
    server_name: ?[]const u8 = null,
    alpn_protocols: AlpnProtocols = &.{},
    /// Must still list the selected group, per RFC 8446 §4.1.2 continuity.
    hybrid_groups: []const NamedGroup = &.{},
    hybrid_share: ?KemShare = null,
    /// Standalone groups remain advertised across retry; `kem_share` carries
    /// the selected group's encapsulation key when HRR chooses one.
    kem_groups: []const NamedGroup = &.{},
    kem_share: ?KemShare = null,
    /// Replaces ClientHello2's supported_groups, which RFC 8446 §4.1.4 keeps
    /// unchanged from ClientHello1. Null keeps the hybrid policy's groups and
    /// the present keypairs.
    advertised_groups: ?[]const NamedGroup = null,
    /// RFC 8446 §4.1.2 requires the RFC 8449 offer to survive a retry.
    record_size_limit: ?u16 = null,
    /// Extensions carried verbatim in ClientHello1 must stay in ClientHello2
    /// (RFC 8446 §4.1.2); `pre_shared_key` stays reserved for the PSK tail.
    extra_extensions: []const extension_type.ExtraExtension = &.{},
    /// A compatible PSK stays in ClientHello2 with a recomputed binder.
    /// RFC 8446 §4.2.11.2.
    psk: ?RetryPsk = null,
};

/// Total extensions length for ClientHello2: the selected group's one
/// key_share, an optional cookie, and the retained PSK.
fn retryExtensionsLen(params: RetryParams) RetryEncodeError!u16 {
    const sni: usize = if (params.server_name) |n| try sniExtLen(n) else 0;
    const alpn: usize = if (params.alpn_protocols.len == 0)
        0
    else
        try alpnExtLen(params.alpn_protocols);
    const cookie_len: usize = if (params.cookie) |c| ext_header_len + 2 + c.len else 0;
    const psk_len: usize = if (params.psk) |offer|
        ext_header_len + 2 + 2 + offer.identity.len + 4 + 2 + 1 + offer.binder_len
    else
        0;
    const ks = try singleKeyShareLen(
        params.selected_group,
        params.hybrid_share,
        params.kem_share,
    );
    const groups_len: usize = if (params.advertised_groups) |groups|
        2 + groups.len * 2
    else
        2 + groupCount(
            true,
            params.p384_public_key != null,
            params.kem_groups,
            params.hybrid_groups,
        ) * 2;
    const total: usize = sni +
        alpn +
        ext_supported_versions_len +
        ext_header_len + groups_len +
        ext_sig_algs_len +
        ext_sig_algs_cert_len +
        ext_header_len + 2 + ks +
        ext_psk_kem_len +
        (if (params.record_size_limit != null) record_size_limit_ext_len else 0) +
        try extension_type.extraExtensionsLen(params.extra_extensions) +
        cookie_len +
        psk_len;
    if (total > std.math.maxInt(u16)) return error.ExtensionTooLong;
    return @intCast(total);
}

/// Reject what the wire format cannot express, before any size arithmetic.
fn validateRetryParams(params: RetryParams) RetryEncodeError!void {
    try validateCipherSuites(params.cipher_suites);
    if (params.advertised_groups) |groups| {
        if (groups.len == 0) return error.EmptyAdvertisedGroups;
        for (groups, 0..) |group, index| {
            if (mem.findScalar(NamedGroup, groups[0..index], group) != null)
                return error.InvalidHybridPolicy;
            switch (group) {
                .x25519 => if (!include_x25519) return error.UnsupportedGroup,
                .secp256r1 => {},
                .secp384r1 => if (params.p384_public_key == null)
                    return error.UnsupportedGroup,
                .mlkem768, .mlkem1024 => {
                    if (mem.findScalar(NamedGroup, params.kem_groups, group) == null)
                        return error.InvalidKemPolicy;
                },
                .x25519_mlkem768, .secp256r1_mlkem768, .secp384r1_mlkem1024 => {
                    if (mem.findScalar(NamedGroup, params.hybrid_groups, group) == null)
                        return error.InvalidHybridPolicy;
                },
                else => return error.UnsupportedGroup,
            }
        }
        if (mem.findScalar(NamedGroup, groups, params.selected_group) == null)
            return error.UnsupportedGroup;
    }
    if (params.record_size_limit) |limit| {
        if (limit < min_record_size_limit) return error.RecordSizeLimitTooSmall;
    }
    try extension_type.validateExtraExtensions(params.extra_extensions);
    if (params.cookie) |c| {
        // A zero-length cookie carries no data, so it is a caller bug rather
        // than something the peer asked for.
        if (c.len == 0) return error.BufferTooShort;
        if (c.len > std.math.maxInt(u16)) return error.BufferTooShort;
    }
    if (params.psk) |offer| {
        if (offer.identity.len > std.math.maxInt(u16)) return error.IdentityTooLong;
        if (offer.binder_len != 32 and offer.binder_len != 48)
            return error.InvalidBinderLength;
    }
    if (params.selected_group == .secp384r1 and params.p384_public_key == null)
        return error.UnsupportedGroup;
    try validateHybridGroups(params.hybrid_groups, params.hybrid_share);
    if (params.kem_share) |share| {
        try validateKemShares(params.kem_groups, &.{share});
    } else {
        try capabilities.validateKemGroups(.client, params.kem_groups);
    }
    if (params.selected_group.hybridSpec() != null and
        mem.findScalar(NamedGroup, params.hybrid_groups, params.selected_group) == null)
    {
        return error.UnsupportedGroup;
    }
    if (params.selected_group.kemParameterSet() != null and
        mem.findScalar(NamedGroup, params.kem_groups, params.selected_group) == null)
    {
        return error.UnsupportedGroup;
    }
}

/// key_share with exactly one KeyShareEntry, for the group the
/// HelloRetryRequest selected (RFC 8446 §4.2.8).
fn writeSelectedKeyShare(w: *wire.Writer, params: RetryParams) RetryEncodeError!void {
    const ks_len = try singleKeyShareLen(
        params.selected_group,
        params.hybrid_share,
        params.kem_share,
    );
    w.appendAssumeCapacity(ExtensionType, .key_share);
    w.appendAssumeCapacity(u16, @intCast(2 + ks_len));
    w.appendAssumeCapacity(u16, @intCast(ks_len));
    switch (params.selected_group) {
        .x25519 => {
            w.appendAssumeCapacity(NamedGroup, .x25519);
            w.appendAssumeCapacity(u16, x25519.public_length);
            w.appendSliceAssumeCapacity(&params.x25519_public_key.data);
        },
        .secp256r1 => {
            w.appendAssumeCapacity(NamedGroup, .secp256r1);
            w.appendAssumeCapacity(u16, p256.public_length);
            w.appendSliceAssumeCapacity(&params.p256_public_key.data);
        },
        .secp384r1 => {
            const public_key = params.p384_public_key orelse return error.UnsupportedGroup;
            w.appendAssumeCapacity(NamedGroup, .secp384r1);
            w.appendAssumeCapacity(u16, p384.public_length);
            w.appendSliceAssumeCapacity(&public_key.data);
        },
        .mlkem768, .mlkem1024 => {
            const share = params.kem_share orelse return error.InvalidKemPolicy;
            w.appendAssumeCapacity(NamedGroup, share.group);
            w.appendAssumeCapacity(u16, @intCast(share.data.len));
            w.appendSliceAssumeCapacity(share.data);
        },
        .x25519_mlkem768,
        .secp256r1_mlkem768,
        .secp384r1_mlkem1024,
        => {
            const share = params.hybrid_share orelse return error.InvalidHybridPolicy;
            w.appendAssumeCapacity(NamedGroup, share.group);
            w.appendAssumeCapacity(u16, @intCast(share.data.len));
            w.appendSliceAssumeCapacity(share.data);
        },
        else => return error.UnsupportedGroup,
    }
}

/// cookie (RFC 8446 §4.2.2), echoed verbatim from the HelloRetryRequest.
fn writeCookie(w: *wire.Writer, cookie: ?[]const u8) void {
    const c = cookie orelse return;
    w.appendAssumeCapacity(ExtensionType, .cookie);
    w.appendAssumeCapacity(u16, @intCast(2 + c.len));
    w.appendAssumeCapacity(u16, @intCast(c.len));
    w.appendSliceAssumeCapacity(c);
}

/// pre_shared_key retained from ClientHello1, again the last extension
/// (RFC 8446 §4.2.11). The binder is emitted as zeroes so the caller can
/// recompute it over ClientHello1 ‖ HelloRetryRequest ‖ this prefix (§4.2.11.2).
fn writeRetryPsk(w: *wire.Writer, psk: ?RetryPsk) PskEncodeResult {
    var prefix_len: usize = w.end;
    var binder_offset: usize = w.end;
    var binder_len: u8 = 0;
    if (psk) |offer| {
        const identities_len: usize = 2 + 2 + offer.identity.len + 4;
        const binders_len: usize = 2 + 1 + offer.binder_len;
        w.appendAssumeCapacity(ExtensionType, .pre_shared_key);
        w.appendAssumeCapacity(u16, @intCast(identities_len + binders_len));
        w.appendAssumeCapacity(u16, @intCast(identities_len - 2));
        w.appendAssumeCapacity(u16, @intCast(offer.identity.len));
        w.appendSliceAssumeCapacity(offer.identity);
        w.appendAssumeCapacity(u32, offer.obfuscated_ticket_age);
        prefix_len = w.end;
        w.appendAssumeCapacity(u16, @intCast(binders_len - 2));
        w.appendAssumeCapacity(u8, offer.binder_len);
        binder_offset = w.end;
        var binder_buf: [48]u8 = @splat(0);
        w.appendSliceAssumeCapacity(binder_buf[0..offer.binder_len]);
        binder_len = offer.binder_len;
    }
    return .{
        .msg = w.buffered(),
        .prefix_len = prefix_len,
        .binder_offset = binder_offset,
        .binder_len = binder_len,
    };
}

/// Encode ClientHello2 in response to a HelloRetryRequest.
///
/// RFC 8446 §4.1.2: the second ClientHello is identical to the first except
/// that key_share carries only a KeyShareEntry for the selected group, and a
/// cookie is echoed when the HelloRetryRequest provided one.
pub fn encodeRetry(out: []u8, params: RetryParams) RetryEncodeError!PskEncodeResult {
    try validateRetryParams(params);
    const ext_len = try retryExtensionsLen(params);
    const encoded_len = handshake_header_len + bodyFixedLen(params.cipher_suites.len) + ext_len;
    if (out.len < encoded_len) return error.BufferTooShort;

    var w: wire.Writer = .init(out);
    writePrologue(&w, params.random, params.cipher_suites, ext_len);
    try writeNameAndAlpn(&w, params.server_name, params.alpn_protocols);
    writeSupportedVersions(&w);
    // ClientHello2 keeps ClientHello1's supported_groups unchanged, so P-256
    // stays listed even when its key went unused in the first flight.
    if (params.advertised_groups) |groups| {
        writeSupportedGroupsOverride(&w, groups);
    } else {
        writeSupportedGroups(
            &w,
            true,
            params.p384_public_key != null,
            params.kem_groups,
            params.hybrid_groups,
        );
    }
    writeSignatureAlgorithms(&w);
    try writeSelectedKeyShare(&w, params);
    writePskKeyExchangeModes(&w, if (params.psk) |offer| offer.mode else .psk_dhe_ke);
    writeRecordSizeLimit(&w, params.record_size_limit);
    writeExtras(&w, params.extra_extensions);
    writeCookie(&w, params.cookie);
    return writeRetryPsk(&w, params.psk);
}

fn validateHybridGroups(
    groups: []const NamedGroup,
    share: ?KemShare,
) capabilities.HybridPolicyError!void {
    if (share) |value| {
        if (mem.findScalar(NamedGroup, groups, value.group) == null)
            return error.InvalidHybridPolicy;
        const expected_len = value.group.publicKeyLen() orelse
            return error.InvalidHybridPolicy;
        if (value.data.len != @as(usize, expected_len))
            return error.InvalidHybridPolicy;
    }
    try capabilities.validateHybridGroups(.client, groups);
}

fn validateKemShares(
    groups: []const NamedGroup,
    shares: []const KemShare,
) capabilities.KemPolicyError!void {
    try capabilities.validateKemGroups(.client, groups);
    if (shares.len > groups.len) return error.InvalidKemPolicy;
    for (shares, 0..) |share, index| {
        if (mem.findScalar(NamedGroup, groups, share.group) == null)
            return error.InvalidKemPolicy;
        for (shares[0..index]) |earlier| {
            if (earlier.group == share.group) return error.InvalidKemPolicy;
        }
        const expected_len = share.group.publicKeyLen() orelse
            return error.InvalidKemPolicy;
        if (share.data.len != expected_len) return error.InvalidKemPolicy;
    }
}

/// Encoded ClientHello plus the offsets needed to patch its PSK binder.
/// `prefix_len` covers the message through the identities and excludes the
/// binders list. RFC 8446 §4.2.11.2.
pub const PskEncodeResult = struct {
    msg: []u8,
    prefix_len: usize,
    binder_offset: usize,
    binder_len: u8,
};

/// One pre_shared_key offer: the identity's opaque bytes, its obfuscated
/// ticket age, and its binder entry. RFC 8446 §4.2.11: the binders list
/// carries exactly one binder per identity, in offer order. `binder.len` is
/// the hash output of the PSK's cipher suite (§4.2.11.2: the binder is an
/// HMAC over the transcript hash, Finished-style), so 32 bytes claim SHA-256
/// and 48 claim SHA-384.
pub const PskOffer = struct {
    identity: []const u8,
    obfuscated_ticket_age: u32,
    binder: []const u8,
};

/// Iterator over the parallel (PskIdentity, binder) pairs of a
/// pre_shared_key ext_data (identities list + binders list, RFC 8446
/// §4.2.11). Yields each offer in offer order.
///
/// Both readers are bounded to their own vectors: an entry-header read can
/// never consume bytes past the identities-vector end into the binders
/// region. Without that bound, a one-byte-short identities vector let the
/// u16 entry-length read cross into the binders bytes and the
/// `vector_end - pos` bounds check underflowed usize (#103 review P0/P1).
pub const PskOfferIter = struct {
    identities: wire.Reader,
    binders: wire.Reader,

    pub const Error = error{
        InvalidExtensionLength,
        InvalidVectorLength,
        UnexpectedEof,
    };

    pub fn init(psk_ext: []const u8) Error!PskOfferIter {
        var header: wire.Reader = .init(psk_ext);
        const identities_len = try header.read(u16);
        // The binders list (at least its 2-byte length) must follow the
        // identities. Widen: identities_len is attacker-controlled u16.
        if (@as(usize, 2) + identities_len + 2 > psk_ext.len)
            return error.InvalidExtensionLength;
        const binders_start: usize = 2 + identities_len;
        var tail: wire.Reader = .init(psk_ext[binders_start..]);
        const binders_len = try tail.read(u16);
        // The binders list must end exactly at ext_data end. Widen before
        // the add: binders_len is attacker-controlled u16.
        if (@as(usize, 2) + binders_len != psk_ext.len - binders_start)
            return error.InvalidExtensionLength;
        return .{
            .identities = .init(psk_ext[2..binders_start]),
            .binders = .init(psk_ext[binders_start + 2 ..]),
        };
    }

    pub fn next(self: *PskOfferIter) Error!?PskOffer {
        if (self.identities.end >= self.identities.buffer.len) {
            // Identities exhausted: the binders list must be exhausted too —
            // §4.2.11 requires one binder per identity.
            if (self.binders.end != self.binders.buffer.len)
                return error.InvalidVectorLength;
            return null;
        }
        // Each identity entry is a u16 length, the identity, and a 4-byte
        // obfuscated_ticket_age. Widen the length before the add: the u16
        // entry length is attacker-controlled.
        const identity_len = try self.identities.read(u16);
        if (self.identities.remaining().len < @as(usize, identity_len) + 4)
            return error.InvalidVectorLength;
        const identity = try self.identities.readSlice(identity_len);
        const obfuscated_ticket_age = try self.identities.read(u32);
        // Binder entry: 1-byte length + binder bytes.
        const binder_len = try self.binders.read(u8);
        if (self.binders.remaining().len < binder_len)
            return error.InvalidVectorLength;
        const binder = try self.binders.readSlice(binder_len);
        return .{
            .identity = identity,
            .obfuscated_ticket_age = obfuscated_ticket_age,
            .binder = binder,
        };
    }
};

// RFC 8446 §4.2.11 — pre_shared_key ext_data: identities vector (2-byte
// length + entries of u16 length, opaque identity, 4-byte age) followed by
// the parallel binders vector (2-byte length + entries of 1-byte length,
// binder).
test "PskOfferIter: walks identity/binder pairs in offer order" {
    const ext = [_]u8{
        0x00, 0x10, // identities list length: 16
        0x00, 0x03, 'a', 'b', 'c', 0x00, 0x00, 0x00, 0x2a, // "abc", age 42
        0x00, 0x01, 'z', 0xff, 0xff, 0xff, 0xff, // "z", age max
        0x00, 0x06, // binders list length: 6
        0x02, 0xaa, 0xbb, // 2-byte binder for "abc"
        0x02, 0xcc, 0xdd, // 2-byte binder for "z"
    };
    var iter: PskOfferIter = try .init(&ext);
    const first = (try iter.next()).?;
    try testing.expectEqualSlices(u8, "abc", first.identity);
    try testing.expectEqual(@as(u32, 42), first.obfuscated_ticket_age);
    try testing.expectEqualSlices(u8, &.{ 0xaa, 0xbb }, first.binder);
    const second = (try iter.next()).?;
    try testing.expectEqualSlices(u8, "z", second.identity);
    try testing.expectEqual(@as(u32, std.math.maxInt(u32)), second.obfuscated_ticket_age);
    try testing.expectEqualSlices(u8, &.{ 0xcc, 0xdd }, second.binder);
    try testing.expect((try iter.next()) == null);
}

// RFC 8446 §4.2.11 — the identities and binders vectors must fit inside
// ext_data and each entry inside its vector. All length fields are
// peer-controlled.
test "PskOfferIter: rejects oversized lengths" {
    // identities vector claims more bytes than ext_data holds.
    const bad_list = [_]u8{ 0x10, 0x00, 0x00, 0x01, 'a', 0, 0, 0, 0, 0x00, 0x00 };
    try testing.expectError(error.InvalidExtensionLength, PskOfferIter.init(&bad_list));

    // binders vector claims more bytes than ext_data holds.
    const bad_binders = [_]u8{
        0x00, 0x07, // identities list length: 7
        0x00, 0x01,
        'a',  0,
        0,    0,
        0,
        0x40, 0x00, // binders list length: 16384
    };
    try testing.expectError(error.InvalidExtensionLength, PskOfferIter.init(&bad_binders));

    // Identity entry claims a length longer than the vector holds.
    const bad_entry = [_]u8{
        0x00, 0x07, // identities list length: 7
        0xff, 0xff, // identity length: 65535
        'a',  0,    0, 0, 0, // only 5 bytes remain in the vector
        0x00, 0x00,
    };
    var iter: PskOfferIter = try .init(&bad_entry);
    try testing.expectError(error.InvalidVectorLength, iter.next());

    // Binder entry claims a length longer than the vector holds.
    const bad_binder = [_]u8{
        0x00, 0x07, // identities list length: 7
        0x00, 0x01,
        'a',  0,
        0,    0,
        0,
        0x00, 0x03, // binders list length: 3
        0xff, 0x00, 0x00, // binder length 255 with only 2 bytes present
    };
    var binder_iter: PskOfferIter = try .init(&bad_binder);
    try testing.expectError(error.InvalidVectorLength, binder_iter.next());
}

// RFC 8446 §4.2.11 — the identities vector must contain whole PskIdentity
// entries. A trailing slack byte must be an error, never a read past the
// vector end: this is the #103-review P0/P1 usize-underflow regression (the
// u16 entry-length read used to be bounds-checked against the whole
// ext_data, so it consumed binders bytes and `vector_end - pos` wrapped).
test "PskOfferIter: rejects a slack-byte identities vector" {
    const ext = [_]u8{
        0x00, 0x08, // identities list length: 8 (7 entry + 1 slack)
        0x00, 0x01, 'a', 0x00, 0x00, 0x00, 0x00, // one whole entry
        0x00, // one slack byte inside the identities vector
        0x00, 0x03, // binders list length: 3
        0x02, 0xaa, 0xbb, // one binder, paired with the one identity
    };
    var iter: PskOfferIter = try .init(&ext);
    try testing.expectEqualSlices(u8, "a", (try iter.next()).?.identity);
    // The slack byte: no whole entry header fits, so the walk must end with
    // an error, not a panic and not a silent skip.
    try testing.expectError(error.UnexpectedEof, iter.next());
}

// RFC 8446 §4.2.11 — one binder per identity: extra binder entries after
// the identities are exhausted are a vector-length violation.
test "PskOfferIter: rejects more binders than identities" {
    const ext = [_]u8{
        0x00, 0x07, // identities list length: 7
        0x00, 0x01,
        'a',  0x00,
        0x00, 0x00,
        0x00,
        0x00, 0x06, // binders list length: 6
        0x02, 0xaa,
        0xbb,
        0x02, 0xcc, 0xdd, // a second binder with no second identity
    };
    var iter: PskOfferIter = try .init(&ext);
    try testing.expect((try iter.next()) != null);
    try testing.expectError(error.InvalidVectorLength, iter.next());
}

/// The single pre_shared_key offer `encodeWithPsk` frames.
// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one knob
pub const PskParams = struct {
    mode: PskKeyExchangeMode,
    /// The ticket bytes of a resumption PSK, or the identity of an external
    /// one (RFC 8446 §4.2.11.1, RFC 9257 §4).
    identity: []const u8,
    /// `(ticket_age + ticket_age_add) mod 2^32` for a resumption PSK.
    obfuscated_ticket_age: u32,
    /// Hash length of the PSK's cipher suite: 32 for SHA-256, 48 for SHA-384.
    binder_len: u8,
    early_data: EarlyDataOffer = .none,
};

/// Errors from `encodeWithPsk`.
pub const PskEncodeError = error{
    BufferTooShort,
    EmptyAdvertisedGroups,
    EmptyKeyShareGroups,
    UnsupportedGroup,
    EmptyCipherSuites,
    UnsupportedCipherSuite,
    InvalidServerName,
    ServerNameTooLong,
    IdentityTooLong,
    InvalidBinderLength,
    ExtensionTooLong,
    ReservedExtension,
    DuplicateExtension,
    TooManyAlpnBytes,
    EmptyAlpnProtocol,
    AlpnProtocolTooLong,
    InvalidHybridPolicy,
    HybridGroupUnavailable,
    InvalidKemPolicy,
    KemGroupUnavailable,
    RecordSizeLimitTooSmall,
};

fn validatePskParams(psk: PskParams) PskEncodeError!void {
    if (psk.identity.len > std.math.maxInt(u16)) return error.IdentityTooLong;
    if (psk.binder_len != 32 and psk.binder_len != 48) return error.InvalidBinderLength;
}

/// Extensions block length for a resumption ClientHello: the shared set, plus
/// early_data when offered, the caller's extras, and pre_shared_key.
fn pskExtLen(params: EncodeParams, psk: PskParams) PskEncodeError!u16 {
    try validateEncodeParams(params);
    const base: usize = try baseExtensionsLen(params);
    const early: usize = if (psk.early_data == .offer) ext_header_len else 0;
    const offer: usize = ext_header_len + 2 + 2 + psk.identity.len + 4 + 2 + 1 + psk.binder_len;
    const total = base + early + offer +
        (if (params.record_size_limit != null) record_size_limit_ext_len else 0) +
        try extension_type.extraExtensionsLen(params.extra_extensions);
    if (total > std.math.maxInt(u16)) return error.ExtensionTooLong;
    return @intCast(total);
}

/// early_data (RFC 8446 §4.2.10) with empty ext_data. It must precede
/// pre_shared_key, which is last (RFC 8446 §4.2.11).
fn writeEarlyData(w: *wire.Writer, offer: EarlyDataOffer) void {
    if (offer == .none) return;
    w.appendAssumeCapacity(ExtensionType, .early_data);
    w.appendAssumeCapacity(u16, 0);
}

/// pre_shared_key (RFC 8446 §4.2.11) with one identity and a zero-filled
/// binder. Returns the offsets the caller needs to patch the binder in.
fn writePskOffer(w: *wire.Writer, psk: PskParams) PskEncodeResult {
    const identities_len: usize = 2 + 2 + psk.identity.len + 4;
    const binders_len: usize = 2 + 1 + psk.binder_len;
    w.appendAssumeCapacity(ExtensionType, .pre_shared_key);
    w.appendAssumeCapacity(u16, @intCast(identities_len + binders_len));
    w.appendAssumeCapacity(u16, @intCast(identities_len - 2));
    w.appendAssumeCapacity(u16, @intCast(psk.identity.len));
    w.appendSliceAssumeCapacity(psk.identity);
    w.appendAssumeCapacity(u32, psk.obfuscated_ticket_age);
    // The binder hash covers the message through the identities, and stops
    // before the binders list length (RFC 8446 §4.2.11.2).
    const prefix_len = w.end;
    w.appendAssumeCapacity(u16, @intCast(binders_len - 2));
    w.appendAssumeCapacity(u8, psk.binder_len);
    const binder_offset = w.end;
    var zero_binder: [48]u8 = @splat(0);
    w.appendSliceAssumeCapacity(zero_binder[0..psk.binder_len]);
    return .{
        .msg = w.buffered(),
        .prefix_len = prefix_len,
        .binder_offset = binder_offset,
        .binder_len = psk.binder_len,
    };
}

/// Encode a ClientHello offering a PSK for session resumption. Builds the full
/// message with `psk_key_exchange_modes` and a `pre_shared_key` extension (the
/// LAST extension, RFC 8446 §4.2.11) carrying one identity. The binder is left
/// zero-filled: the caller computes it over `msg[0..prefix_len]` and writes it
/// at `msg[binder_offset..][0..binder_len]`.
///
/// RFC 8446 §4.1.3, §4.2.11
pub fn encodeWithPsk(
    out: []u8,
    params: EncodeParams,
    psk: PskParams,
) PskEncodeError!PskEncodeResult {
    try validatePskParams(psk);
    const ext_len = try pskExtLen(params, psk);
    const encoded_len = handshake_header_len + bodyFixedLen(params.cipher_suites.len) + ext_len;
    if (out.len < encoded_len) return error.BufferTooShort;

    var w: wire.Writer = .init(out);
    writePrologue(&w, params.random, params.cipher_suites, ext_len);
    try writeNameAndAlpn(&w, params.server_name, params.alpn_protocols);
    writeSupportedVersions(&w);
    if (params.advertised_groups) |groups| {
        writeSupportedGroupsOverride(&w, groups);
    } else {
        writeSupportedGroups(
            &w,
            params.public_key_p256 != null,
            params.public_key_p384 != null,
            params.kem_groups,
            params.hybrid_groups,
        );
    }
    writeSignatureAlgorithms(&w);
    if (params.key_share_groups) |groups| {
        writeKeySharesOverride(&w, groups, params);
    } else if (params.advertised_groups) |groups| {
        writeKeySharesFromAdvertised(&w, groups, params);
    } else {
        writeKeyShares(
            &w,
            params.public_key,
            params.public_key_p256,
            params.public_key_p384,
            params.kem_groups,
            params.kem_shares,
            params.hybrid_share,
        );
    }
    writePskKeyExchangeModes(&w, psk.mode);
    writeEarlyData(&w, psk.early_data);
    writeRecordSizeLimit(&w, params.record_size_limit);
    writeExtras(&w, params.extra_extensions);
    return writePskOffer(&w, psk);
}

/// Errors from `parse`.
pub const ParseError = error{
    UnexpectedEof,
    InvalidHandshakeType,
    InvalidHandshakeLength,
    InvalidVectorLength,
    InvalidExtensionLength,
    InvalidEnumTag,
    InvalidCompressionMethod,
    DuplicateExtension,
    DuplicateKeyShare,
    MissingExtension,
    UnsupportedTlsVersion,
    UnsupportedKeyShare,
    MalformedKeyShare,
    /// No offered CertificateVerify scheme overlaps this build. RFC 8446
    /// §4.2.3 negotiation failure, distinct from a forbidden peer selection.
    NoCommonSignatureScheme,
    IllegalParameter,
    /// RFC 8449 §4 — RecordSizeLimit is at least 64.
    RecordSizeLimitTooSmall,
    /// `ParseOptions.received` had no slot left.
    ExtensionSinkFull,
};

/// What `parse` keeps beyond the extensions the engine understands itself.
// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one knob
pub const ParseOptions = struct {
    /// Extension types the caller wants the bytes for. The engine ignores any
    /// other type it does not handle, as RFC 8446 §4.1.2 requires; only the
    /// types listed here are kept. Only `.extension_type` is read.
    allowed_extensions: []const extension_type.ExtraExtension = &.{},
    /// Caller storage for the allowed extensions the client sent. Slices in the
    /// result borrow the input message.
    received: ?*extension_type.ExtensionSink = null,
};

/// A parsed ClientHello message. RFC 8446 §4.1.2.
///
/// Every slice and key-share pointer borrows the caller-supplied `msg` slice;
/// the parsed value is only valid for the lifetime of that buffer.
pub const Parsed = struct {
    cipher_suites: []const u8,
    legacy_session_id: []const u8,
    signature_schemes: []const u8,
    /// RFC 8446 §4.2.3 — `signature_algorithms_cert` list when sent by the
    /// client, or null when omitted (callers fall back to `signature_schemes`).
    signature_schemes_cert: ?[]const u8,
    server_name: ?[]const u8,
    alpn_protocols: []const u8,
    groups: SupportedGroups,
    /// Borrowed X25519 client share (32 bytes) in the ClientHello buffer.
    public_key: ?*const [x25519.public_length]u8,
    /// Borrowed SEC1 uncompressed P-256 client share (65 bytes).
    public_key_p256: ?*const [p256.public_length]u8,
    /// Borrowed SEC1 uncompressed P-384 client share (97 bytes).
    public_key_p384: ?*const [p384.public_length]u8,
    /// RFC 10024 hybrid key_share values borrowed from the ClientHello.
    hybrid_key_shares: buffer.Array(ParsedKemKeyShare, 3),
    /// draft-ietf-tls-mlkem §4.1 standalone encapsulation keys.
    kem_key_shares: buffer.Array(ParsedKemKeyShare, 2),
    /// All framed key_share entries, saturating at two. Unknown groups remain
    /// ignorable for initial negotiation but cannot hide in ClientHello2.
    key_share_entry_count: u8,
    /// RFC 8449 §4 — the offered TLSInnerPlaintext receive limit.
    record_size_limit: ?u16,
    /// Offered ClientHello extensions tracked for validating server responses.
    offered_extensions: OfferedExtensions,
    /// pre_shared_key extension (RFC 8446 §4.2.11), if present. `psk_ext`
    /// points at the full extension ext_data (identities + binders) in the
    /// ClientHello buffer; `binders_offset` is the byte offset within the
    /// ClientHello message where the binders list begins (the binder hash
    /// covers msg[0..binders_offset]). Null when the client did not offer PSK.
    psk_ext: ?[]const u8,
    binders_offset: usize,
    /// psk_key_exchange_modes (RFC 8446 §4.2.9), if present. Slice into the
    /// ClientHello buffer (the modes list, after the list-length byte).
    psk_key_exchange_modes: ?[]const u8,
    /// Whether the client offered the early_data extension (0-RTT).
    /// RFC 8446 §4.2.10.
    offered_early_data: bool,
    /// The allowed extensions the client sent, in wire order, borrowed from the
    /// ClientHello. Empty unless `ParseOptions.received` was supplied.
    extensions: []const extension_type.ExtraExtension,

    /// A ClientHello with the given cipher-suite vector and every optional
    /// extension absent.
    pub fn init(cipher_suites: []const u8) Parsed {
        return .{
            .cipher_suites = cipher_suites,
            .legacy_session_id = &.{},
            .signature_schemes = &.{},
            .signature_schemes_cert = null,
            .server_name = null,
            .alpn_protocols = &.{},
            .groups = .empty,
            .public_key = null,
            .public_key_p256 = null,
            .public_key_p384 = null,
            .hybrid_key_shares = .empty,
            .kem_key_shares = .empty,
            .key_share_entry_count = 0,
            .record_size_limit = null,
            .offered_extensions = .empty,
            .psk_ext = null,
            .binders_offset = 0,
            .psk_key_exchange_modes = null,
            .offered_early_data = false,
            .extensions = &.{},
        };
    }

    /// RFC 8446 §4.2.3 — effective certificate signature-scheme vector:
    /// `signature_algorithms_cert` when present, else `signature_algorithms`.
    pub fn certificateSignatureSchemes(self: Parsed) []const u8 {
        return self.signature_schemes_cert orelse self.signature_schemes;
    }

    pub fn offersSuite(self: Parsed, suite: CipherSuite) bool {
        var i: usize = 0;
        while (i < self.cipher_suites.len) : (i += 2) {
            if (memx.readInt(u16, self.cipher_suites[i..][0..2]) == @backingInt(suite))
                return true;
        }
        return false;
    }

    /// Return the first server-preferred protocol also present in the client's
    /// ALPN ProtocolNameList. Returned slice points at `server_protocols`, not
    /// the ClientHello buffer, so it is stable for server flight encoding.
    pub fn selectAlpn(self: Parsed, server_protocols: []const []const u8) ?[]const u8 {
        for (server_protocols) |server_protocol| {
            var r: wire.Reader = .init(self.alpn_protocols);
            while (r.end < self.alpn_protocols.len) {
                const len = r.read(u8) catch return null;
                const client_protocol = r.readSlice(len) catch return null;
                if (mem.eql(u8, server_protocol, client_protocol)) return server_protocol;
            }
        }
        return null;
    }
};

comptime {
    assert(@sizeOf(Parsed) <= 336);
}

/// Parse a ClientHello handshake message (RFC 8446 §4.1.2).
///
/// Every extension the engine does not handle itself is ignored, as §4.1.2
/// requires. A protocol built on TLS reads its own extension through
/// `opts.allowed_extensions` and `opts.received` instead (QUIC's transport
/// parameters, RFC 9001 §8.2).
pub fn parse(msg: []const u8, opts: ParseOptions) ParseError!Parsed {
    var header = try parseClientHelloHeader(msg);
    var parsed: Parsed = .init(header.cipher_suites);
    parsed.legacy_session_id = header.legacy_session_id;
    const seen = try parseExtensions(
        &header.reader,
        msg,
        header.extensions_end,
        &parsed,
        opts,
    );
    if (opts.received) |sink| parsed.extensions = sink.slice();
    try validateClientHello(parsed, seen);
    return parsed;
}

/// A ClientHello body up to the extensions block, with `reader` parked on that
/// block's first byte.
const ClientHelloHeader = struct {
    reader: wire.Reader,
    legacy_session_id: []const u8,
    cipher_suites: []const u8,
    extensions_end: usize,
};

/// Read the fixed and variably-sized fields that precede the extensions block.
/// Every length here is peer-controlled, so each is widened to usize before it
/// is added to anything.
fn parseClientHelloHeader(msg: []const u8) ParseError!ClientHelloHeader {
    if (msg.len < handshake_header_len + 2 + 32 + 1 + 2 + 1 + 2) return error.UnexpectedEof;
    var r: wire.Reader = .init(msg);
    if (r.assumeRead(handshake.Type) != .client_hello) return error.InvalidHandshakeType;
    if (r.assumeRead(u24) != msg.len - handshake_header_len) return error.InvalidHandshakeLength;

    // RFC 8446 §4.1.2 — legacy_version is a frozen echo, but a peer that sends
    // SSLv3 or older there is not a TLS 1.3 client. The real version lives in
    // supported_versions (§4.2.1).
    if (@backingInt(r.assumeRead(ProtocolVersion)) <= 0x0300)
        return error.UnsupportedTlsVersion;
    r.assumeSkip(32); // random

    const session_id_len = r.assumeRead(u8);
    if (session_id_len > 32) return error.InvalidVectorLength;
    if (r.remaining().len < @as(usize, session_id_len) + 2) return error.UnexpectedEof;
    const legacy_session_id = r.assumeReadSlice(session_id_len);

    const cipher_suites_len = r.assumeRead(u16);
    if (cipher_suites_len == 0 or cipher_suites_len % 2 != 0)
        return error.InvalidVectorLength;
    if (r.remaining().len < @as(usize, cipher_suites_len) + 1) return error.UnexpectedEof;
    const cipher_suites = r.assumeReadSlice(cipher_suites_len);

    // RFC 8446 §4.1.2 — legacy_compression_methods is exactly one null method.
    const compression_len = r.assumeRead(u8);
    if (compression_len != 1) return error.InvalidCompressionMethod;
    if (r.remaining().len < @as(usize, compression_len) + 2) return error.UnexpectedEof;
    if (r.assumeRead(CompressionMethod) != .no_compression)
        return error.InvalidCompressionMethod;

    const extensions_len = r.assumeRead(u16);
    if (extensions_len != msg.len - r.end) return error.InvalidExtensionLength;
    const extensions_end = r.end + extensions_len;
    try extension_type.rejectDuplicateExtensions(msg[r.end..extensions_end]);
    return .{
        .reader = r,
        .legacy_session_id = legacy_session_id,
        .cipher_suites = cipher_suites,
        .extensions_end = extensions_end,
    };
}

/// Extensions whose second copy is a protocol error. One byte of set covers
/// all of them, and the block is walked once, so nothing is scanned twice.
const SeenExtension = enum {
    server_name,
    supported_groups,
    alpn,
    supported_versions,
    signature_algorithms,
    signature_algorithms_cert,
    key_share,
};

/// Reader position and buffer identity an extension handler needs after the
/// framing has been consumed.
const ExtensionFrame = struct {
    msg: []const u8,
    /// One past the last byte of the extension just read.
    reader_end: usize,
    /// One past the last byte of the whole extensions block.
    extensions_end: usize,
};

/// Walk the extensions block in wire order, filling `parsed` in place and
/// recording which unique extensions were present. RFC 8446 §4.1.2.
fn parseExtensions(
    r: *wire.Reader,
    msg: []const u8,
    extensions_end: usize,
    parsed: *Parsed,
    opts: ParseOptions,
) ParseError!std.EnumSet(SeenExtension) {
    var seen: std.EnumSet(SeenExtension) = .empty;
    while (r.end < extensions_end) {
        if (extensions_end - r.end < 4) return error.InvalidExtensionLength;
        const ext_type = r.assumeRead(ExtensionType);
        const ext_len = r.assumeRead(u16);
        if (ext_len > extensions_end - r.end) return error.InvalidExtensionLength;
        const ext = r.assumeReadSlice(ext_len);
        if (try parseUniqueExtension(ext_type, ext, parsed, &seen)) continue;
        const frame: ExtensionFrame = .{
            .msg = msg,
            .reader_end = r.end,
            .extensions_end = extensions_end,
        };
        try parseTrailingExtension(ext_type, ext, frame, parsed, opts);
    }
    if (r.end != extensions_end) return error.InvalidExtensionLength;
    return seen;
}

/// Extensions that fill a `Parsed` field and may appear at most once. Returns
/// false when `ext_type` is not one of them, leaving it to the caller.
fn parseUniqueExtension(
    ext_type: ExtensionType,
    ext: []const u8,
    parsed: *Parsed,
    seen: *std.EnumSet(SeenExtension),
) ParseError!bool {
    switch (ext_type) {
        .server_name => {
            if (seen.contains(.server_name)) return error.DuplicateExtension;
            seen.insert(.server_name);
            parsed.server_name = try parseSni(ext);
            // Tracked for EncryptedExtensions validation, not for §4.1.2.
            parsed.offered_extensions.insert(.server_name);
        },
        .supported_groups => {
            if (seen.contains(.supported_groups)) return error.DuplicateExtension;
            seen.insert(.supported_groups);
            parsed.groups = try parseSupportedGroups(ext);
        },
        .alpn => {
            if (seen.contains(.alpn)) return error.DuplicateExtension;
            seen.insert(.alpn);
            parsed.alpn_protocols = try parseAlpn(ext);
        },
        .supported_versions => {
            if (seen.contains(.supported_versions)) return error.DuplicateExtension;
            seen.insert(.supported_versions);
            try parseSupportedVersions(ext);
        },
        .signature_algorithms => {
            if (seen.contains(.signature_algorithms)) return error.DuplicateExtension;
            seen.insert(.signature_algorithms);
            parsed.signature_schemes = try parseSignatureAlgorithms(ext);
        },
        .signature_algorithms_cert => {
            if (seen.contains(.signature_algorithms_cert)) return error.DuplicateExtension;
            seen.insert(.signature_algorithms_cert);
            parsed.signature_schemes_cert = try parseSignatureAlgorithms(ext);
        },
        .key_share => {
            if (seen.contains(.key_share)) return error.DuplicateExtension;
            seen.insert(.key_share);
            const shares = try parseKeyShare(ext);
            parsed.public_key = shares.x25519;
            parsed.public_key_p256 = shares.p256;
            parsed.public_key_p384 = shares.p384;
            parsed.hybrid_key_shares = shares.hybrid;
            parsed.kem_key_shares = shares.kem;
            parsed.key_share_entry_count = shares.entry_count;
        },
        else => return false,
    }
    return true;
}

/// Extensions that set a presence flag, keep a borrowed vector, or belong to a
/// protocol built on TLS. None of them may appear twice, which
/// `rejectDuplicateExtensions` has already rejected.
fn parseTrailingExtension(
    ext_type: ExtensionType,
    ext: []const u8,
    frame: ExtensionFrame,
    parsed: *Parsed,
    opts: ParseOptions,
) ParseError!void {
    switch (ext_type) {
        .record_size_limit => {
            // RFC 8449 §4 — retain the value for negotiation and reject the
            // reserved 0..63 range with illegal_parameter. Values above the
            // TLS 1.3 maximum remain legal here because a server cannot know
            // which future extension or version enabled them.
            if (ext.len != 2) return error.InvalidExtensionLength;
            const limit = memx.readInt(u16, ext[0..2]);
            if (limit < min_record_size_limit) return error.RecordSizeLimitTooSmall;
            parsed.record_size_limit = limit;
            parsed.offered_extensions.insert(.record_size_limit);
        },
        .early_data => {
            // RFC 8446 §4.2.10 — early_data in ClientHello has empty ext_data.
            if (ext.len != 0) return error.InvalidExtensionLength;
            parsed.offered_early_data = true;
            parsed.offered_extensions.insert(.early_data);
        },
        .psk_key_exchange_modes => {
            // RFC 8446 §4.2.9. ext_data = 1-byte list length + modes.
            if (ext.len < 2) return error.InvalidExtensionLength;
            const list_len = ext[0];
            if (@as(usize, list_len) + 1 != ext.len) return error.InvalidExtensionLength;
            parsed.psk_key_exchange_modes = ext[1..];
        },
        .pre_shared_key => {
            // RFC 8446 §4.2.11 — pre_shared_key MUST be the last extension.
            if (frame.reader_end != frame.extensions_end) return error.IllegalParameter;
            if (ext.len < 4) return error.InvalidExtensionLength;
            const identities_len = (@as(usize, ext[0]) << 8) | ext[1];
            if (2 + identities_len + 2 > ext.len) return error.InvalidExtensionLength;
            parsed.psk_ext = ext;
            // Binder transcript hash covers msg up to the binders list
            // (excluding the binders list itself). §4.2.11.2.
            const ext_offset = @intFromPtr(ext.ptr) - @intFromPtr(frame.msg.ptr);
            parsed.binders_offset = ext_offset + 2 + identities_len;
        },
        // RFC 8446 §4.1.2 — an unrecognized extension is ignored, unless the
        // caller listed the type and asked to receive it verbatim.
        else => if (opts.received) |sink| {
            const value = @backingInt(ext_type);
            for (opts.allowed_extensions) |candidate| {
                if (candidate.extension_type != value) continue;
                if (!sink.append(.{ .extension_type = value, .data = ext }))
                    return error.ExtensionSinkFull;
                break;
            }
        },
    }
}

/// The extensions a ClientHello must carry (RFC 8446 §4.1.2), and the shares
/// whose group must therefore appear in supported_groups (§4.2.7, §4.2.8).
fn validateClientHello(parsed: Parsed, seen: std.EnumSet(SeenExtension)) ParseError!void {
    if (!seen.contains(.supported_versions)) return error.UnsupportedTlsVersion;
    if (!seen.contains(.supported_groups) or
        !seen.contains(.signature_algorithms) or
        !seen.contains(.key_share))
        return error.MissingExtension;
    if (!hasSupportedHandshakeSignatureScheme(parsed.signature_schemes))
        return error.NoCommonSignatureScheme;
    if (parsed.public_key != null and !parsed.groups.contains(.x25519))
        return error.IllegalParameter;
    if (parsed.public_key_p256 != null and !parsed.groups.contains(.secp256r1))
        return error.IllegalParameter;
    if (parsed.public_key_p384 != null and !parsed.groups.contains(.secp384r1))
        return error.IllegalParameter;
    for (parsed.hybrid_key_shares.constSlice()) |share| {
        if (!parsed.groups.contains(share.group)) return error.IllegalParameter;
    }
    for (parsed.kem_key_shares.constSlice()) |share| {
        if (!parsed.groups.contains(share.group)) return error.IllegalParameter;
    }
}

/// The pre-P-256 encoders take an X25519 key and emit only that share, so the
/// wire-layout assertions built on them describe the default build. An
/// approved-only build carries a P-256 first flight instead.
fn clientHelloWithSniForTest(out: []u8, name: ?[]const u8) ![]const u8 {
    const base = try encodeForTest(out, .zero, .zero, null, &.{});
    const list_len = if (name) |n| 3 + n.len else 0;
    var w: wire.Writer = .init(out[base.len..]);
    w.appendAssumeCapacity(ExtensionType, .server_name);
    w.appendAssumeCapacity(u16, @intCast(2 + list_len));
    w.appendAssumeCapacity(u16, @intCast(list_len));
    if (name) |n| {
        w.appendAssumeCapacity(SniNameType, .host_name);
        w.appendAssumeCapacity(u16, @intCast(n.len));
        w.appendSliceAssumeCapacity(n);
    }
    const total_len = base.len + ext_header_len + 2 + list_len;
    const extensions_at = handshake_header_len + bodyFixedLen(cipher_suite_count) - 2;
    const extensions_len = mem.readInt(u16, out[extensions_at..][0..2], .big);
    mem.writeInt(u16, out[extensions_at..][0..2], @intCast(
        @as(usize, extensions_len) + total_len - base.len,
    ), .big);
    mem.writeInt(u24, out[1..4], @intCast(total_len - handshake_header_len), .big);
    return out[0..total_len];
}

// RFC 6066 §3, RFC 1035 §2.3.4 — 253 presentation octets fit a 255-octet DNS name.
test "parse: preserves boundary SNI names as borrowed slices" {
    const maximum = @as([63]u8, @splat('a')) ++ "." ++
        @as([63]u8, @splat('b')) ++ "." ++
        @as([63]u8, @splat('c')) ++ "." ++
        @as([61]u8, @splat('d'));
    const names: [2][]const u8 = .{ "a", maximum };
    for (names) |name| {
        var buf: [1024]u8 = undefined;
        const message = try clientHelloWithSniForTest(&buf, name);
        const parsed: Parsed = try parse(message, .{});
        try testing.expectEqual(name.len, parsed.server_name.?.len);
        try testing.expectEqualStrings(name, parsed.server_name.?);
        try testing.expectEqual(
            @intFromPtr(message.ptr) + message.len - name.len,
            @intFromPtr(parsed.server_name.?.ptr),
        );
        const encoded = try encodeForTest(&buf, .zero, .zero, name, &.{});
        try testing.expectEqual(try encodedLenForTest(name, &.{}), encoded.len);
    }
}

// RFC 6066 §3 — ServerNameList is a nonempty vector.
test "parse: rejects an empty SNI name list" {
    var buf: [1024]u8 = undefined;
    const message = try clientHelloWithSniForTest(&buf, null);
    try testing.expectError(error.InvalidVectorLength, parse(message, .{}));
}

// RFC 6066 §3 — HostName is a nonempty vector.
test "parse: rejects an empty SNI host name" {
    var buf: [1024]u8 = undefined;
    const message = try clientHelloWithSniForTest(&buf, "");
    try testing.expectError(error.InvalidVectorLength, parse(message, .{}));
}

// RFC 6066 §3, RFC 1035 §2.3.4 — apply the encoder's DNS length policy on input.
test "parse: rejects an SNI name beyond the DNS length limit" {
    const name = @as([63]u8, @splat('a')) ++ "." ++
        @as([63]u8, @splat('b')) ++ "." ++
        @as([63]u8, @splat('c')) ++ "." ++
        @as([62]u8, @splat('d'));
    var buf: [1024]u8 = undefined;
    const message = try clientHelloWithSniForTest(&buf, name);
    try testing.expectError(error.InvalidVectorLength, parse(message, .{}));
}

// RFC 6066 §3 — emit no empty HostName, including through length preflight.
test "encode: rejects an empty SNI host name" {
    var buf: [1024]u8 = undefined;
    const params = try paramsForTest(.zero, .zero, "", &.{});
    try testing.expectError(error.InvalidServerName, encode(&buf, params));
    try testing.expectError(error.InvalidServerName, encodedLen(params));
}

// RFC 1035 §2.3.4 — length preflight applies the same bound as the encoder.
test "encodedLen: rejects an SNI name beyond the DNS length limit" {
    const name: [254]u8 = @splat('a');
    const oversized: [65535]u8 = @splat('a');
    // A P-256 key rides along only where this build does not advertise X25519;
    // the name policy is what these two cases assert either way.
    const too_long = try paramsForTest(.zero, .zero, &name, &.{});
    const too_long_far = try paramsForTest(.zero, .zero, &oversized, &.{});
    try testing.expectError(error.ServerNameTooLong, encodedLen(too_long));
    try testing.expectError(error.ServerNameTooLong, encodedLen(too_long_far));
}

fn parseSni(ext: []const u8) ParseError!?[]const u8 {
    if (ext.len < 2) return error.InvalidExtensionLength;
    var r: wire.Reader = .init(ext);
    const list_len = r.assumeRead(u16);
    if (list_len != ext.len - 2) return error.InvalidExtensionLength;
    if (list_len == 0) return error.InvalidVectorLength;
    if (r.remaining().len < 1 + 2) return error.InvalidVectorLength;
    const name_type = r.assumeRead(SniNameType);
    const name_len = r.assumeRead(u16);
    if (r.remaining().len < name_len) return error.InvalidVectorLength;
    const name = r.assumeReadSlice(name_len);
    if (r.end != ext.len) return error.InvalidVectorLength;
    if (name_type != .host_name) return null;
    validateServerNameLen(name) catch return error.InvalidVectorLength;
    return name;
}

fn parseAlpn(ext: []const u8) ParseError![]const u8 {
    if (ext.len < 2) return error.InvalidExtensionLength;
    var r: wire.Reader = .init(ext);
    const list_len = r.assumeRead(u16);
    if (list_len != ext.len - 2) return error.InvalidExtensionLength;
    return r.assumeReadSlice(list_len);
}

fn parseSupportedVersions(ext: []const u8) ParseError!void {
    if (ext.len < 1) return error.InvalidVectorLength;
    var r: wire.Reader = .init(ext);
    const list_len = r.assumeRead(u8);
    if (list_len != ext.len - 1 or list_len % 2 != 0) return error.InvalidVectorLength;
    while (r.end < ext.len) {
        if (r.assumeRead(ProtocolVersion) == .tls_1_3) return;
    }
    return error.UnsupportedTlsVersion;
}

// Closed mirror of NamedGroup's named tags. EnumSet(NamedGroup) would be 8 KiB
// because NamedGroup is non-exhaustive enum(u16); this keeps the set tiny.
const KnownGroup = enum {
    x25519,
    secp256r1,
    secp384r1,
    mlkem768,
    mlkem1024,
    secp256r1_mlkem768,
    x25519_mlkem768,
    secp384r1_mlkem1024,

    fn fromNamed(group: NamedGroup) ?KnownGroup {
        return switch (group) {
            .x25519 => .x25519,
            .secp256r1 => .secp256r1,
            .secp384r1 => .secp384r1,
            .mlkem768 => .mlkem768,
            .mlkem1024 => .mlkem1024,
            .secp256r1_mlkem768 => .secp256r1_mlkem768,
            .x25519_mlkem768 => .x25519_mlkem768,
            .secp384r1_mlkem1024 => .secp384r1_mlkem1024,
            else => null,
        };
    }
};

comptime {
    const named = @typeInfo(NamedGroup).@"enum";
    const known = @typeInfo(KnownGroup).@"enum";
    for (0..named.field_names.len) |i| {
        var found = false;
        for (0..known.field_names.len) |j| {
            const same = mem.eql(u8, named.field_names[i], known.field_names[j]);
            if (same) found = true;
        }
        assert(found);
    }
}

pub const SupportedGroups = struct {
    set: std.EnumSet(KnownGroup),

    /// No groups supported.
    pub const empty: SupportedGroups = .{ .set = .empty };

    pub fn contains(self: SupportedGroups, group: NamedGroup) bool {
        const known = KnownGroup.fromNamed(group) orelse return false;
        return self.set.contains(known);
    }

    pub fn insert(self: *SupportedGroups, group: NamedGroup) void {
        const known = KnownGroup.fromNamed(group) orelse return;
        self.set.insert(known);
    }

    fn hasImplemented(self: SupportedGroups) bool {
        return (capabilities.supportsGroup(.server, .x25519) and self.contains(.x25519)) or
            (capabilities.supportsGroup(.server, .secp256r1) and self.contains(.secp256r1)) or
            (capabilities.supportsGroup(.server, .secp384r1) and self.contains(.secp384r1)) or
            (capabilities.supportsGroup(.server, .mlkem768) and self.contains(.mlkem768)) or
            (capabilities.supportsGroup(.server, .mlkem1024) and self.contains(.mlkem1024)) or
            (capabilities.supportsGroup(.server, .x25519_mlkem768) and
                self.contains(.x25519_mlkem768)) or
            (capabilities.supportsGroup(.server, .secp256r1_mlkem768) and
                self.contains(.secp256r1_mlkem768)) or
            (capabilities.supportsGroup(.server, .secp384r1_mlkem1024) and
                self.contains(.secp384r1_mlkem1024));
    }
};

comptime {
    assert(@sizeOf(SupportedGroups) <= @sizeOf(usize));
}

fn parseSupportedGroups(ext: []const u8) ParseError!SupportedGroups {
    if (ext.len < 2) return error.InvalidVectorLength;
    var r: wire.Reader = .init(ext);
    const list_len = r.assumeRead(u16);
    if (list_len != ext.len - 2 or list_len % 2 != 0) return error.InvalidVectorLength;
    var groups: SupportedGroups = .empty;
    while (r.end < ext.len) groups.insert(r.assumeRead(NamedGroup));
    if (!groups.hasImplemented()) return error.UnsupportedKeyShare;
    return groups;
}

fn parseSignatureAlgorithms(ext: []const u8) ParseError![]const u8 {
    if (ext.len < 2) return error.InvalidVectorLength;
    var r: wire.Reader = .init(ext);
    const list_len = r.assumeRead(u16);
    if (list_len == 0 or list_len != ext.len - 2 or list_len % 2 != 0)
        return error.InvalidVectorLength;
    return r.assumeReadSlice(list_len);
}

fn hasSupportedHandshakeSignatureScheme(schemes: []const u8) bool {
    var i: usize = 0;
    while (i < schemes.len) : (i += 2) {
        const wire_scheme = memx.readInt(u16, schemes[i..][0..2]);
        const scheme: SignatureScheme = @fromBackingInt(wire_scheme);
        if (capabilities.supportsCertificateVerifyScheme(scheme)) return true;
    }
    return false;
}

const ParsedKeyShares = struct {
    x25519: ?*const [x25519.public_length]u8 = null,
    p256: ?*const [p256.public_length]u8 = null,
    p384: ?*const [p384.public_length]u8 = null,
    hybrid: buffer.Array(ParsedKemKeyShare, 3) = .empty,
    kem: buffer.Array(ParsedKemKeyShare, 2) = .empty,
    entry_count: u8 = 0,
};

/// RFC 10024 hybrid key_share stored in both ParsedKeyShares and Parsed.
pub const ParsedKemKeyShare = struct {
    group: NamedGroup,
    data: []const u8,
};

fn parseKeyShare(ext: []const u8) ParseError!ParsedKeyShares {
    if (ext.len < 2) return error.InvalidVectorLength;
    var r: wire.Reader = .init(ext);
    const client_shares_len = r.assumeRead(u16);
    if (client_shares_len != ext.len - 2) return error.InvalidVectorLength;
    var shares: ParsedKeyShares = .{};
    while (r.end < ext.len) {
        if (r.remaining().len < 4) return error.InvalidVectorLength;
        const group = r.assumeRead(NamedGroup);
        const key_len = r.assumeRead(u16);
        if (r.remaining().len < key_len) return error.InvalidVectorLength;
        const key = r.assumeReadSlice(key_len);
        if (shares.entry_count < 2) shares.entry_count += 1;
        switch (group) {
            .x25519 => {
                if (shares.x25519 != null) return error.DuplicateKeyShare;
                if (key.len != x25519.public_length) return error.MalformedKeyShare;
                shares.x25519 = key[0..x25519.public_length];
            },
            .secp256r1 => {
                if (shares.p256 != null) return error.DuplicateKeyShare;
                if (key.len != p256.public_length) return error.MalformedKeyShare;
                if (key[0] != 0x04) return error.MalformedKeyShare;
                shares.p256 = key[0..p256.public_length];
            },
            .secp384r1 => {
                if (shares.p384 != null) return error.DuplicateKeyShare;
                if (key.len != p384.public_length) return error.MalformedKeyShare;
                if (key[0] != 0x04) return error.MalformedKeyShare;
                shares.p384 = key[0..p384.public_length];
            },
            // draft-ietf-tls-mlkem §4.1 — the client share is exactly the
            // selected parameter set's encapsulation key.
            .mlkem768, .mlkem1024 => {
                for (shares.kem.constSlice()) |share| {
                    if (share.group == group) return error.DuplicateKeyShare;
                }
                if (key.len != group.publicKeyLen().?) return error.MalformedKeyShare;
                shares.kem.append(.{ .group = group, .data = key }) catch
                    return error.MalformedKeyShare;
            },
            // RFC 10024 §4.1 — role-specific exact lengths; NIST-curve
            // components use uncompressed SEC1 points.
            .x25519_mlkem768, .secp256r1_mlkem768, .secp384r1_mlkem1024 => {
                for (shares.hybrid.constSlice()) |share| {
                    if (share.group == group) return error.DuplicateKeyShare;
                }
                if (key.len != group.publicKeyLen().?) return error.MalformedKeyShare;
                if ((group == .secp256r1_mlkem768 or
                    group == .secp384r1_mlkem1024) and key[0] != 0x04)
                {
                    return error.MalformedKeyShare;
                }
                shares.hybrid.append(.{ .group = group, .data = key }) catch
                    return error.MalformedKeyShare;
            },
            else => {},
        }
    }
    return shares;
}

test "encode: size matches encodedLen" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, "server", &.{});
    try testing.expectEqual(try encodedLenForTest("server", &.{}), encoded.len);
}

// RFC 8446 §4.2.11 — pre_shared_key is the last extension; the binder prefix
// ends after the identities; the binder placeholder is zero-filled and at the
// reported offset.
test "encodeWithPsk: pre_shared_key is last, binder prefix and offset are correct" {
    const x_key: x25519.PublicKey = .init(@splat(0x11));
    const identity = [_]u8{ 0xaa, 0xbb, 0xcc };
    var buf: [1024]u8 = undefined;
    const r = try encodeWithPsk(&buf, try paramsForTest(.zero, x_key, null, &.{}), .{
        .mode = .psk_dhe_ke,
        .identity = &identity,
        .obfuscated_ticket_age = 0x11223344,
        .binder_len = 32,
    });
    try testing.expect(r.msg.len > 0);

    // pre_shared_key (0x0029) must be the last extension. Scan extensions and
    // confirm 0x0029 is the final one and psk_key_exchange_modes (0x002d)
    // precedes it.
    var seen_psk_last = false;
    var seen_kem = false;
    var i: usize = 39; // skip header(4)+version(2)+random(32)+sid_len(1)
    i += 0; // sid is empty
    i += 2 + cipher_suite_count * 2 + 1 + 1 + 2; // cipher suites + compression + ext list len
    while (i + 4 <= r.msg.len) {
        const ext_type = (@as(u16, r.msg[i]) << 8) | r.msg[i + 1];
        const ext_data_len = (@as(u16, r.msg[i + 2]) << 8) | r.msg[i + 3];
        if (ext_type == @backingInt(ExtensionType.psk_key_exchange_modes)) seen_kem = true;
        if (ext_type == @backingInt(ExtensionType.pre_shared_key)) {
            // Must be the last extension: no bytes after its ext_data.
            try testing.expectEqual(i + 4 + ext_data_len, r.msg.len);
            seen_psk_last = true;
        }
        i += 4 + ext_data_len;
    }
    try testing.expect(seen_psk_last);
    try testing.expect(seen_kem);

    // The binder placeholder is zero-filled at the reported offset.
    try testing.expectEqual(@as(usize, r.binder_offset + r.binder_len), r.msg.len);
    for (r.msg[r.binder_offset..][0..r.binder_len]) |b| try testing.expectEqual(@as(u8, 0), b);

    // The prefix ends right after the identities (before the binders list
    // length field). prefix_len + 2 (binders list len) + 1 (binder entry len)
    // + binder_len == msg.len.
    try testing.expectEqual(r.prefix_len + 2 + 1 + r.binder_len, r.msg.len);
}

// RFC 8446 §4.2.11.2 — binders use the associated PSK hash length. Reject an
// unsupported caller-provided length instead of slicing past fixed storage.
test "encodeWithPsk: rejects unsupported binder length" {
    var buf: [1024]u8 = undefined;
    try testing.expectError(
        error.InvalidBinderLength,
        encodeWithPsk(&buf, try paramsForTest(.zero, .zero, null, &.{}), .{
            .mode = .psk_dhe_ke,
            .identity = &.{0x01},
            .obfuscated_ticket_age = 0,
            .binder_len = 255,
        }),
    );
}

// RFC 8446 §4.2.11 — parse() extracts the pre_shared_key extension, records
// the binder transcript prefix offset, and validates that pre_shared_key is
// the last extension.
test "parse: ClientHello with pre_shared_key round-trips" {
    const x_key: x25519.PublicKey = .init(@splat(0x11));
    const identity = [_]u8{ 0xaa, 0xbb, 0xcc };
    var buf: [1024]u8 = undefined;
    const r = try encodeWithPsk(&buf, try paramsForTest(.zero, x_key, null, &.{}), .{
        .mode = .psk_dhe_ke,
        .identity = &identity,
        .obfuscated_ticket_age = 0x11223344,
        .binder_len = 32,
    });
    const parsed = try parse(r.msg, .{});
    try testing.expect(parsed.psk_ext != null);
    try testing.expect(parsed.psk_key_exchange_modes != null);
    // binders_offset matches the encoder's prefix_len (both point at the start
    // of the binders list within the message).
    try testing.expectEqual(r.prefix_len, parsed.binders_offset);
    // The identity appears in the parsed ext_data.
    try testing.expect(mem.find(u8, parsed.psk_ext.?, &identity) != null);
}

// RFC 8446 §4.2.8 — encodedLen accounts for the P-256 key share too.
test "encode: P-256 key share size matches encodedLen" {
    const x_key: x25519.PublicKey = .init(@splat(0x11));
    var p_key: p256.PublicKey = .init(@splat(0x22));
    p_key.data[0] = 0x04;
    var buf: [512]u8 = undefined;
    const params: EncodeParams = .{
        .random = .zero,
        .public_key = x_key,
        .public_key_p256 = p_key,
        .server_name = "server",
    };
    const encoded = try encode(&buf, params);
    try testing.expectEqual(try encodedLen(params), encoded.len);
}

test "encode: handshake type and legacy version" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
    try testing.expectEqual(@as(u8, 0x01), encoded[0]);
    try testing.expectEqual(@as(u8, 0x03), encoded[4]);
    try testing.expectEqual(@as(u8, 0x03), encoded[5]);
}

test "encode: cipher suites match backend capabilities" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
    const cs_offset = 39; // header(4) + version(2) + random(32) + session_id(1)
    try testing.expectEqual(
        @as(u16, @intCast(cipher_suite_count * 2)),
        memx.readInt(u16, encoded[cs_offset..][0..2]),
    );
    inline for (supported_cipher_suites, 0..) |suite, i| {
        try testing.expectEqual(
            @backingInt(suite),
            memx.readInt(u16, encoded[cs_offset + 2 + i * 2 ..][0..2]),
        );
    }
}

// RFC 8446 §4.1.2 — without compatibility mode, legacy_session_id is empty.
test "encode: legacy_session_id is empty" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
    const session_id_len_offset = 38; // header(4) + legacy_version(2) + random(32)
    try testing.expectEqual(@as(u8, 0), encoded[session_id_len_offset]);
}

// RFC 8446 §4.2.7 — the default test helper ClientHello advertises X25519 only.
test "encode: supported_groups leads with the advertised group" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
    const ext = try findExtension(encoded, .supported_groups);
    try testing.expectEqual(@as(u16, 2), memx.readInt(u16, ext[0..2]));
    const first_group = memx.readInt(u16, ext[2..][0..2]);
    try testing.expectEqual(@backingInt(first_flight_group), first_group);
}

// RFC 8446 §4.2.7, §4.2.8, RFC 10024 §4.1 — the hybrid group and its share lead
// both lists, at fixed offsets and lengths. A server that breaks ties by client
// order (BoringSSL inside an equipreference tier) then reaches the
// post-quantum group first. The share bytes come from the RNG in production, so
// this pins the shape instead of the content. Reverting the order to
// hybrid-last must fail here.
test "encode: hybrid group and key_share lead both lists" {
    if (comptime !capabilities.supportsHybridGroup(.client, .x25519_mlkem768))
        return error.SkipZigTest;

    var kem: [1216]u8 = undefined;
    for (&kem, 0..) |*byte, i| byte.* = @truncate(i);
    var p256_key: p256.PublicKey = .init(@splat(0));
    p256_key.data[0] = 0x04;

    var buf: [4096]u8 = undefined;
    const encoded = try encode(&buf, .{
        .random = .zero,
        .public_key = .init(@splat(0x11)),
        .public_key_p256 = p256_key,
        .hybrid_groups = &.{.x25519_mlkem768},
        .hybrid_share = .{ .group = .x25519_mlkem768, .data = &kem },
    });

    const groups = try findExtension(encoded, .supported_groups);
    try testing.expectEqual(
        @backingInt(NamedGroup.x25519_mlkem768),
        memx.readInt(u16, groups[2..][0..2]),
    );

    const shares = try findExtension(encoded, .key_share);
    try testing.expectEqual(
        @backingInt(NamedGroup.x25519_mlkem768),
        memx.readInt(u16, shares[2..][0..2]),
    );
    try testing.expectEqual(@as(u16, 1216), memx.readInt(u16, shares[4..][0..2]));
    try testing.expectEqualSlices(u8, &kem, shares[6..][0..1216]);

    // 1459 for a libcrypto row: header, three key shares (hybrid, X25519,
    // P-256), twelve chain schemes, and eight CertificateVerify schemes.
    // Native's CertificateVerify row adds rsa_pss_rsae_sha512 (+2); a build
    // with P-521/SHA-512 adds it to both scheme lists (+4). Any layout change
    // moves these.
    var expected_len: usize = 1459;
    if (comptime capabilities.supportsCertificateVerifyScheme(.rsa_pss_rsae_sha512))
        expected_len += 2;
    if (comptime capabilities.supportsCertificateSignatureScheme(.ecdsa_secp521r1_sha512))
        expected_len += 4;
    try testing.expectEqual(expected_len, encoded.len);
}

// RFC 8446 §4.2.8 — the first flight carries one KeyShareEntry, for the group
// the build advertises.
test "encode: key_share carries the advertised group's public key" {
    const key: x25519.PublicKey = .init(.{
        0x99, 0x38, 0x1d, 0xe5, 0x60, 0xe4, 0xbd, 0x43,
        0xd2, 0x3d, 0x8e, 0x43, 0x5a, 0x7d, 0xba, 0xfe,
        0xb3, 0xc0, 0x6e, 0x51, 0xc1, 0x3c, 0xae, 0x4d,
        0x54, 0x13, 0x69, 0x1e, 0x52, 0x9a, 0xaf, 0x2c,
    });
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, key, null, &.{});
    const parsed = try parse(encoded, .{});
    switch (first_flight_group) {
        .x25519 => try testing.expectEqualSlices(u8, &key.data, parsed.public_key.?),
        .secp256r1 => {
            const expected = try testP256PublicKey();
            try testing.expectEqualSlices(u8, &expected.data, parsed.public_key_p256.?);
        },
        else => unreachable,
    }
}

// RFC 8446 §4.2.7, §4.2.8 — client P-256 support advertises secp256r1
// and sends a matching uncompressed key share in the first ClientHello.
test "encode: includes X25519 and secp256r1 key shares" {
    const x_key: x25519.PublicKey = .init(@splat(0x11));
    var p_key: p256.PublicKey = .init(@splat(0x22));
    p_key.data[0] = 0x04;

    var buf: [512]u8 = undefined;
    const encoded = try encode(&buf, .{
        .random = .zero,
        .public_key = x_key,
        .public_key_p256 = p_key,
    });
    const parsed = try parse(encoded, .{});

    try testing.expect(parsed.groups.contains(.secp256r1));
    try testing.expectEqual(include_x25519, parsed.groups.contains(.x25519));
    if (comptime include_x25519)
        try testing.expectEqualSlices(u8, &x_key.data, parsed.public_key.?);
    try testing.expectEqualSlices(u8, &p_key.data, parsed.public_key_p256.?);
}

// RFC 8446 §4.2.7, §4.2.8 — client P-384 support advertises secp384r1
// and sends a matching uncompressed 97-byte key share in the first ClientHello.
test "encode: includes X25519, secp256r1, and secp384r1 key shares" {
    const x_key: x25519.PublicKey = .init(@splat(0x11));
    var p_key: p256.PublicKey = .init(@splat(0x22));
    p_key.data[0] = 0x04;
    var p384_key: p384.PublicKey = .init(@splat(0x33));
    p384_key.data[0] = 0x04;

    var buf: [768]u8 = undefined;
    const encoded = try encode(&buf, .{
        .random = .zero,
        .public_key = x_key,
        .public_key_p256 = p_key,
        .public_key_p384 = p384_key,
    });
    const parsed = try parse(encoded, .{});

    try testing.expect(parsed.groups.contains(.secp256r1));
    try testing.expect(parsed.groups.contains(.secp384r1));
    try testing.expectEqual(include_x25519, parsed.groups.contains(.x25519));
    if (comptime include_x25519)
        try testing.expectEqualSlices(u8, &x_key.data, parsed.public_key.?);
    try testing.expectEqualSlices(u8, &p_key.data, parsed.public_key_p256.?);
    try testing.expectEqualSlices(u8, &p384_key.data, parsed.public_key_p384.?);
}

// RFC 8446 §4.2.8.2 — P-384 key shares use uncompressed SEC1 points (97 bytes).
test "encode: three key shares size matches encodedLen" {
    const x_key: x25519.PublicKey = .init(@splat(0x11));
    var p_key: p256.PublicKey = .init(@splat(0x22));
    p_key.data[0] = 0x04;
    var p384_key: p384.PublicKey = .init(@splat(0x33));
    p384_key.data[0] = 0x04;
    var buf: [768]u8 = undefined;
    const params: EncodeParams = .{
        .random = .zero,
        .public_key = x_key,
        .public_key_p256 = p_key,
        .public_key_p384 = p384_key,
        .server_name = "server",
    };
    const encoded = try encode(&buf, params);
    try testing.expectEqual(try encodedLen(params), encoded.len);
}

// RFC 8446 §4.2.8 — ClientHello parse accepts secp384r1 key share with the
// correct 97-byte uncompressed point.
test "parse: accepts secp384r1 key share" {
    const seed = stdx.fmt.comptimeHex("000102030405060708090a0b0c0d0e0f" ++
        "101112131415161718191a1b1c1d1e1f" ++
        "202122232425262728292a2b2c2d2e2f");
    const p384_keypair = try p384.KeyPair.generateDeterministic(.init(seed));

    var buf: [768]u8 = undefined;
    const encoded = try encode(&buf, .{
        .random = .zero,
        .public_key = .init(@splat(0)),
        .public_key_p256 = uncompressedP256ForTest(),
        .public_key_p384 = p384_keypair.public_key,
    });
    const parsed = try parse(encoded, .{});
    try testing.expect(parsed.groups.contains(.secp384r1));
    try testing.expectEqualSlices(
        u8,
        &p384_keypair.public_key.data,
        parsed.public_key_p384.?,
    );
}

// RFC 8446 §4.2.8.2 — compressed P-384 points are not valid TLS key shares.
test "parse: rejects compressed secp384r1 key share" {
    var p384_key: p384.PublicKey = .init(@splat(0x33));
    p384_key.data[0] = 0x02; // compressed prefix
    var buf: [768]u8 = undefined;
    const encoded = try encode(&buf, .{
        .random = .zero,
        .public_key = .init(@splat(0)),
        .public_key_p256 = uncompressedP256ForTest(),
        .public_key_p384 = p384_key,
    });
    try testing.expectError(error.MalformedKeyShare, parse(encoded, .{}));
}

// RFC 8446 §4.1.4, §4.2.8 — ClientHello2 key_share uses the HRR selected group.
test "encodeRetry: secp384r1 selected, no cookie" {
    const x_key: x25519.PublicKey = .init(@splat(0x11));
    var p_key: p256.PublicKey = .init(@splat(0x22));
    p_key.data[0] = 0x04;
    var p384_key: p384.PublicKey = .init(@splat(0x33));
    p384_key.data[0] = 0x04;

    var buf: [512]u8 = undefined;
    const encoded = try encodeRetry(&buf, .{
        .random = .zero,
        .x25519_public_key = x_key,
        .p256_public_key = p_key,
        .p384_public_key = p384_key,
        .selected_group = .secp384r1,
    });
    const parsed = try parse(encoded.msg, .{});

    // key_share must contain only secp384r1.
    try testing.expect(parsed.public_key == null);
    try testing.expect(parsed.public_key_p256 == null);
    try testing.expectEqualSlices(u8, &p384_key.data, parsed.public_key_p384.?);

    // supported_groups must still advertise all three groups.
    try testing.expectEqual(include_x25519, parsed.groups.contains(.x25519));
    try testing.expect(parsed.groups.contains(.secp256r1));
    try testing.expect(parsed.groups.contains(.secp384r1));
}

test "encode: SNI present when server_name set" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, "example.com", &.{});
    var found = false;
    var i: usize = 0;
    while (i + 1 < encoded.len) : (i += 1) {
        if (encoded[i] == 0x00 and encoded[i + 1] == 0x00) {
            found = true;
            break;
        }
    }
    try testing.expect(found);
}

test "encode: SNI absent when server_name is null" {
    var buf: [512]u8 = undefined;
    const with = try encodeForTest(&buf, .zero, .zero, "example.com", &.{});
    const without = try encodeForTest(&buf, .zero, .zero, null, &.{});
    try testing.expect(with.len > without.len);
}

test "encode: supported_versions contains TLS 1.3" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
    const ext = try findExtension(encoded, .supported_versions);
    try testing.expectEqualSlices(u8, &.{ 0x02, 0x03, 0x04 }, ext);
}

// RFC 8446 §4.2.3 — signature_algorithms advertises CertificateVerify
// schemes the active backend supports.
test "encode: signature_algorithms match backend capabilities" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
    const ext = try findExtension(encoded, .signature_algorithms);
    try expectSignatureSchemeList(ext, supported_signature_schemes);
}

// RFC 8446 §4.2.3 — signature_algorithms_cert advertises certificate-specific
// signature algorithms separately from CertificateVerify algorithms.
test "encode: signature_algorithms_cert match backend capabilities" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
    const ext = try findExtension(encoded, .signature_algorithms_cert);
    try expectSignatureSchemeList(ext, supported_certificate_signature_schemes);
}

test "encode: ALPN present when protocols set" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{ "h2", "http/1.1" });
    var found = false;
    var i: usize = 0;
    while (i + 1 < encoded.len) : (i += 1) {
        if (encoded[i] == 0x00 and encoded[i + 1] == 0x10) {
            const alpn_prefix = [_]u8{ 0x00, 0x0e, 0x00, 0x0c, 0x02, 'h', '2', 0x08 };
            try testing.expectEqualSlices(u8, &alpn_prefix, encoded[i + 2 ..][0..8]);
            found = true;
            break;
        }
    }
    try testing.expect(found);
}

test "encode: rejects invalid ALPN protocols" {
    var buf: [512]u8 = undefined;
    const empty_name = try paramsForTest(.zero, .zero, null, &.{""});
    try testing.expectError(error.EmptyAlpnProtocol, encode(&buf, empty_name));
    const long_name = try paramsForTest(.zero, .zero, null, &.{&@as([256]u8, @splat('a'))});
    try testing.expectError(error.AlpnProtocolTooLong, encode(&buf, long_name));
}

// RFC 7301 §3.1, RFC 8446 §4.2 — the ALPN list and enclosing extension
// vector have independent u16 bounds, so their sums must not wrap u16 first.
test "encode: ALPN and extension lengths reject u16 overflow" {
    const long: [255]u8 = @splat('a');
    const short: [253]u8 = @splat('b');
    var protocols: [256][]const u8 = undefined;
    for (protocols[0..255]) |*protocol| protocol.* = &long;
    protocols[255] = short[0..252];
    try testing.expectEqual(std.math.maxInt(u16), try alpnExtDataLen(&protocols));
    const exact_alpn = try paramsForTest(.zero, .zero, null, &protocols);
    try testing.expectError(error.ExtensionTooLong, encodedLen(exact_alpn));
    protocols[255] = &short;
    const oversized_alpn = try paramsForTest(.zero, .zero, null, &protocols);
    try testing.expectError(error.TooManyAlpnBytes, encodedLen(oversized_alpn));
}

fn expectSignatureSchemeList(ext: []const u8, schemes: []const SignatureScheme) !void {
    try testing.expectEqual(@as(u16, @intCast(schemes.len * 2)), memx.readInt(u16, ext[0..2]));
    for (schemes, 0..) |scheme, i| {
        try testing.expectEqual(
            @backingInt(scheme),
            memx.readInt(u16, ext[2 + i * 2 ..][0..2]),
        );
    }
}

fn rewriteClientHelloForP256(buf: []u8, encoded_len: usize, public_key: p256.PublicKey) !usize {
    const groups = try findExtension(buf[0..encoded_len], .supported_groups);
    groups[2] = 0x00;
    groups[3] = @intCast(@backingInt(NamedGroup.secp256r1));

    const key_share_offset = try findExtensionOffset(buf[0..encoded_len], .key_share);
    const key_share_old_len = memx.readInt(u16, buf[key_share_offset + 2 ..][0..2]);
    const key_share_old_total = ext_header_len + key_share_old_len;
    const key_share_new_len = 2 + 2 + 2 + p256.public_length;
    const key_share_new_total = ext_header_len + key_share_new_len;
    const delta = key_share_new_total - key_share_old_total;
    const tail_src = key_share_offset + key_share_old_total;
    @memmove(buf[tail_src + delta .. encoded_len + delta], buf[tail_src..encoded_len]);

    buf[key_share_offset..][0..10].* = .{
        0x00, 0x33,
        0x00, @intCast(key_share_new_len),
        0x00, @intCast(2 + 2 + p256.public_length),
        0x00, @intCast(@backingInt(NamedGroup.secp256r1)),
        0x00, @intCast(p256.public_length),
    };
    @memcpy(buf[key_share_offset + 10 ..][0..p256.public_length], &public_key.data);

    const new_len = encoded_len + delta;
    const body_len: u24 = @intCast(new_len - handshake_header_len);
    buf[1] = @intCast(body_len >> 16);
    buf[2] = @intCast((body_len >> 8) & 0xff);
    buf[3] = @intCast(body_len & 0xff);
    const old_ext_len = memx.readInt(u16, buf[extensions_len_offset..][0..2]);
    memx.writeInt(u16, buf[extensions_len_offset..][0..2], old_ext_len + @as(u16, @intCast(delta)));
    return new_len;
}

/// Shorten the first-flight key share by one byte without fixing its length
/// field, so the parser sees a truncated share. Works for whichever group this
/// build advertises.
fn truncateFirstFlightShare(buf: []u8, encoded_len: usize) !usize {
    const key_share_offset = try findExtensionOffset(buf[0..encoded_len], .key_share);
    const ext_len = memx.readInt(u16, buf[key_share_offset + 2 ..][0..2]);
    const shares_len = memx.readInt(u16, buf[key_share_offset + 4 ..][0..2]);
    const key_len = memx.readInt(u16, buf[key_share_offset + 8 ..][0..2]);
    assert(key_len == switch (first_flight_group) {
        .x25519 => x25519.public_length,
        .secp256r1 => p256.public_length,
        else => unreachable,
    });

    memx.writeInt(u16, buf[key_share_offset + 2 ..][0..2], ext_len - 1);
    memx.writeInt(u16, buf[key_share_offset + 4 ..][0..2], shares_len - 1);
    memx.writeInt(u16, buf[key_share_offset + 8 ..][0..2], key_len - 1);

    const remove_at = key_share_offset + 10 + key_len - 1;
    @memmove(buf[remove_at .. encoded_len - 1], buf[remove_at + 1 .. encoded_len]);
    const new_len = encoded_len - 1;
    const body_len = memx.readInt(u24, buf[1..4]) - 1;
    memx.writeInt(u24, buf[1..4], body_len);
    const extensions_len = memx.readInt(u16, buf[extensions_len_offset..][0..2]) - 1;
    memx.writeInt(u16, buf[extensions_len_offset..][0..2], extensions_len);
    return new_len;
}

test "parse: encoded ClientHello" {
    const key: x25519.PublicKey = .init(.{
        0x99, 0x38, 0x1d, 0xe5, 0x60, 0xe4, 0xbd, 0x43,
        0xd2, 0x3d, 0x8e, 0x43, 0x5a, 0x7d, 0xba, 0xfe,
        0xb3, 0xc0, 0x6e, 0x51, 0xc1, 0x3c, 0xae, 0x4d,
        0x54, 0x13, 0x69, 0x1e, 0x52, 0x9a, 0xaf, 0x2c,
    });
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, key, "example.com", &.{ "h2", "http/1.1" });
    const parsed = try parse(encoded, .{});
    for (supported_cipher_suites) |suite| {
        try testing.expect(parsed.offersSuite(suite));
    }
    if (comptime !approvedCipherSuite(.chacha20_poly1305_sha256)) {
        try testing.expect(!parsed.offersSuite(.chacha20_poly1305_sha256));
    }
    try testing.expect(parsed.offered_extensions.contains(.server_name));
    try testing.expectEqualStrings("example.com", parsed.server_name.?);
    // The share is for the group this build advertises.
    if (comptime include_x25519) {
        try testing.expectEqualSlices(u8, &key.data, parsed.public_key.?);
    } else {
        const expected = try testP256PublicKey();
        try testing.expectEqualSlices(u8, &expected.data, parsed.public_key_p256.?);
    }
    const alpn_wire = [_]u8{ 0x02, 'h', '2', 0x08, 'h', 't', 't', 'p', '/', '1', '.', '1' };
    try testing.expectEqualSlices(u8, &alpn_wire, parsed.alpn_protocols);
    try testing.expectEqualStrings("http/1.1", parsed.selectAlpn(&.{ "http/1.1", "h2" }).?);
    try testing.expectEqualStrings("h2", parsed.selectAlpn(&.{"h2"}).?);
    try testing.expectEqual(@as(?[]const u8, null), parsed.selectAlpn(&.{"bogus"}));
}

// RFC 8446 §4.2 / RFC 6066 §3 — extension presence is separate from whether
// tls extracted a hostname value from the ServerNameList.
test "parse: tracks offered SNI extension presence" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, "example.com", &.{});
    const sni = try findExtension(encoded, .server_name);
    sni[2] = 1; // unknown ServerName NameType, so Parsed.server_name remains null.

    const parsed = try parse(encoded, .{});
    try testing.expectEqual(@as(?[]const u8, null), parsed.server_name);
    try testing.expect(parsed.offered_extensions.contains(.server_name));
}

// RFC 8449 §4 — ClientHello retains RecordSizeLimit, accepts the TLS 1.3
// maximum and reserved larger offers, and rejects only the forbidden low range.
test "parse: record_size_limit value boundaries" {
    const accepted = [_]u16{ 64, 8165, 16385, 65535 };
    for (accepted) |limit| {
        var buf: [512]u8 = undefined;
        const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
        const ext = [_]u8{ 0x00, 0x1c, 0x00, 0x02, @truncate(limit >> 8), @truncate(limit) };
        const message_len = appendExtension(&buf, encoded.len, &ext);
        const parsed = try parse(buf[0..message_len], .{});
        try testing.expectEqual(@as(?u16, limit), parsed.record_size_limit);
        try testing.expect(parsed.offered_extensions.contains(.record_size_limit));
    }

    for ([_]u16{ 0, 63 }) |limit| {
        var buf: [512]u8 = undefined;
        const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
        const ext = [_]u8{ 0x00, 0x1c, 0x00, 0x02, @truncate(limit >> 8), @truncate(limit) };
        const message_len = appendExtension(&buf, encoded.len, &ext);
        try testing.expectError(
            error.RecordSizeLimitTooSmall,
            parse(buf[0..message_len], .{}),
        );
    }
}

// RFC 8449 §4 — RecordSizeLimit extension_data is exactly two bytes.
test "parse: record_size_limit rejects malformed lengths" {
    const malformed = [_][]const u8{
        &.{ 0x00, 0x1c, 0x00, 0x01, 0x40 },
        &.{ 0x00, 0x1c, 0x00, 0x03, 0x00, 0x40, 0x00 },
    };
    for (malformed) |ext| {
        var buf: [512]u8 = undefined;
        const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
        const message_len = appendExtension(&buf, encoded.len, ext);
        try testing.expectError(
            error.InvalidExtensionLength,
            parse(buf[0..message_len], .{}),
        );
    }
}

// RFC 8449 §5 — a server supporting record_size_limit ignores a simultaneous
// max_fragment_length offer instead of letting its legacy value take over.
test "parse: record_size_limit supersedes max_fragment_length" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
    const with_mfl = appendExtension(&buf, encoded.len, &.{ 0x00, 0x01, 0x00, 0x01, 0x01 });
    const message_len = appendExtension(
        &buf,
        with_mfl,
        &.{ 0x00, 0x1c, 0x00, 0x02, 0x20, 0x00 },
    );
    const parsed = try parse(buf[0..message_len], .{});
    try testing.expectEqual(@as(?u16, 8192), parsed.record_size_limit);
}

// RFC 8449 §4 — both first-flight encoders validate and encode the optional
// offer, and encodedLen accounts for its six wire bytes.
test "encode: record_size_limit is validated and retained" {
    var buf: [512]u8 = undefined;
    var params = try paramsForTest(.zero, .zero, null, &.{});
    const base_len = try encodedLen(params);
    params.record_size_limit = 63;
    try testing.expectError(error.RecordSizeLimitTooSmall, encodedLen(params));
    try testing.expectError(error.RecordSizeLimitTooSmall, encode(&buf, params));
    params.record_size_limit = 8165;
    const encoded = try encode(&buf, params);
    try testing.expectEqual(base_len + record_size_limit_ext_len, encoded.len);
    try testing.expectEqual(@as(?u16, 8165), (try parse(encoded, .{})).record_size_limit);

    var retry_buf: [512]u8 = undefined;
    const retry_p256 = try p256.KeyPair.generateDeterministic(.init(@splat(0x5a)));
    const retry: RetryParams = .{
        .random = .zero,
        .x25519_public_key = .zero,
        .p256_public_key = retry_p256.public_key,
        .selected_group = if (capabilities.supportsGroup(.client, .x25519))
            .x25519
        else
            .secp256r1,
        .record_size_limit = 63,
    };
    try testing.expectError(error.RecordSizeLimitTooSmall, encodeRetry(&retry_buf, retry));
    var valid_retry = retry;
    valid_retry.record_size_limit = 8165;
    const retry_msg = (try encodeRetry(&retry_buf, valid_retry)).msg;
    try testing.expectEqual(@as(?u16, 8165), (try parse(retry_msg, .{})).record_size_limit);
}

// RFC 8446 §4.1.2 — legacy_session_id is bounded to 0..32 bytes.
// RFC 8446 §4.2.7, §4.2.8 — server-side parser accepts P-256-only peers.
test "parse: accepts secp256r1 supported group and key share" {
    const seed = stdx.fmt.comptimeHex("000102030405060708090a0b0c0d0e0f" ++
        "101112131415161718191a1b1c1d1e1f");
    const p256_keypair = try p256.KeyPair.generateDeterministic(.init(seed));
    var buf: [768]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
    const p256_len = try rewriteClientHelloForP256(&buf, encoded.len, p256_keypair.public_key);

    const parsed = try parse(buf[0..p256_len], .{});
    try testing.expect(!parsed.groups.contains(.x25519));
    try testing.expect(parsed.groups.contains(.secp256r1));
    try testing.expect(parsed.public_key == null);
    try testing.expectEqualSlices(
        u8,
        &p256_keypair.public_key.data,
        parsed.public_key_p256.?,
    );
}

// RFC 10024 §7 — standardized hybrid groups are implemented groups when the
// selected backend advertises the required pure ML-KEM parameter set.
test "parseSupportedGroups: records RFC 10024 groups" {
    if (comptime include_x25519) {
        // The default build implements the hybrid group and records it.
        const hybrid_only = try parseSupportedGroups(&.{ 0x00, 0x02, 0x11, 0xec });
        try testing.expect(hybrid_only.contains(.x25519_mlkem768));
    } else {
        // An approved-only build implements no hybrid group, so a list with
        // only one has no group this build can use.
        try testing.expectError(
            error.UnsupportedKeyShare,
            parseSupportedGroups(&.{ 0x00, 0x02, 0x11, 0xec }),
        );
    }

    const groups = try parseSupportedGroups(&.{
        0x00, 0x06,
        0x00, 0x1d, // x25519
        0x00, 0x17, // secp256r1
        0x11, 0xec, // x25519_mlkem768
    });
    try testing.expect(groups.contains(.x25519));
    try testing.expect(groups.contains(.x25519_mlkem768));
    try testing.expect(groups.contains(.secp256r1));
}

// RFC 8446 §4.2.8 — invalid key_exchange length is illegal_parameter input.
test "parse: rejects a malformed first-flight key share" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
    const bad_len = try truncateFirstFlightShare(&buf, encoded.len);
    try testing.expectError(error.MalformedKeyShare, parse(buf[0..bad_len], .{}));
}

// RFC 8446 §4.2.8 — key_share groups must be advertised in supported_groups.
test "parse: rejects key share outside supported_groups" {
    const seed = stdx.fmt.comptimeHex("000102030405060708090a0b0c0d0e0f" ++
        "101112131415161718191a1b1c1d1e1f");
    const p256_keypair = try p256.KeyPair.generateDeterministic(.init(seed));
    var buf: [768]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
    const p256_len = try rewriteClientHelloForP256(&buf, encoded.len, p256_keypair.public_key);
    // Advertise only groups other than the one the key share uses, with one
    // entry this build implements so the list itself is accepted. The share is
    // P-256, so the first entry is whichever classical group is not P-256.
    const groups = try findExtension(buf[0..p256_len], .supported_groups);
    // P-256 is the share, so advertise a different implemented group: X25519
    // in a default build, P-384 where X25519 is not available.
    const other: NamedGroup = if (include_x25519) .x25519 else .secp384r1;
    var i: usize = 2;
    while (i < groups.len) : (i += 2) {
        const group: NamedGroup = other;
        groups[i] = @intCast(@backingInt(group) >> 8);
        groups[i + 1] = @intCast(@backingInt(group) & 0xff);
    }

    try testing.expectError(error.IllegalParameter, parse(buf[0..p256_len], .{}));
}

test "parse: rejects oversized legacy_session_id" {
    inline for (.{ 33, 255 }) |session_id_len| {
        var buf: [512]u8 = undefined;
        const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
        const session_id_len_offset = 38; // header(4) + legacy_version(2) + random(32)
        const session_id_offset = session_id_len_offset + 1;
        const bad_len = encoded.len + session_id_len;
        const body_len: u24 = @intCast(encoded.len - handshake_header_len + session_id_len);

        @memmove(
            buf[session_id_offset + session_id_len .. bad_len],
            encoded[session_id_offset..encoded.len],
        );
        @memset(buf[session_id_offset..][0..session_id_len], 0xaa);
        buf[session_id_len_offset] = session_id_len;
        buf[1] = @truncate(body_len >> 16);
        buf[2] = @truncate(body_len >> 8);
        buf[3] = @truncate(body_len);

        try testing.expectError(error.InvalidVectorLength, parse(buf[0..bad_len], .{}));
    }
}

// RFC 8446 Appendix D.5 — endpoints receiving Hello legacy_version values at
// or below SSLv3 abort with protocol_version; 0x0301 remains version-negotiated
// by the supported_versions extension.
test "parse: rejects SSLv3-or-lower legacy_version" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
    buf[4] = 0x03;
    buf[5] = 0x00;
    try testing.expectError(error.UnsupportedTlsVersion, parse(buf[0..encoded.len], .{}));

    buf[4] = 0x02;
    buf[5] = 0x00;
    try testing.expectError(error.UnsupportedTlsVersion, parse(buf[0..encoded.len], .{}));

    buf[4] = 0x03;
    buf[5] = 0x01;
    _ = try parse(buf[0..encoded.len], .{});
}

test "parse: rejects missing supported_versions" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
    const offset = try findExtensionOffset(encoded, .supported_versions);
    buf[offset + 1] = @intCast(@backingInt(ExtensionType.padding));
    try testing.expectError(error.UnsupportedTlsVersion, parse(buf[0..encoded.len], .{}));
}

test "parse: rejects supported_versions without TLS 1.3" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
    const ext = try findExtension(buf[0..encoded.len], .supported_versions);
    ext[1] = 0x03;
    ext[2] = 0x03;
    try testing.expectError(error.UnsupportedTlsVersion, parse(buf[0..encoded.len], .{}));
}

// RFC 8446 §9.2 — certificate-authenticated ECDHE ClientHello requires
// supported_groups, signature_algorithms, and key_share.
test "parse: rejects missing supported_groups" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
    const offset = try findExtensionOffset(encoded, .supported_groups);
    buf[offset + 1] = @intCast(@backingInt(ExtensionType.padding));
    try testing.expectError(error.MissingExtension, parse(buf[0..encoded.len], .{}));
}

test "parse: rejects missing signature_algorithms" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
    const offset = try findExtensionOffset(encoded, .signature_algorithms);
    buf[offset + 1] = @intCast(@backingInt(ExtensionType.padding));
    try testing.expectError(error.MissingExtension, parse(buf[0..encoded.len], .{}));
}

test "parse: rejects malformed signature_algorithms" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
    const ext = try findExtension(buf[0..encoded.len], .signature_algorithms);
    ext[1] = 0;
    try testing.expectError(error.InvalidVectorLength, parse(buf[0..encoded.len], .{}));
}

// RFC 8446 §4.2.3 — TLS 1.3 CertificateVerify signatures cannot use legacy
// SHA-1 or obsolete TLS 1.2 hash/signature pairs.
test "parse: rejects signature_algorithms without TLS 1.3 handshake scheme" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
    const ext = try findExtension(buf[0..encoded.len], .signature_algorithms);
    var i: usize = 2;
    while (i < ext.len) : (i += 2) {
        ext[i] = 0x02;
        ext[i + 1] = 0x01;
    }
    try testing.expectError(error.NoCommonSignatureScheme, parse(buf[0..encoded.len], .{}));
}

test "parse: rejects malformed ClientHello" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});

    var bad_type: [512]u8 = undefined;
    @memcpy(bad_type[0..encoded.len], encoded);
    bad_type[0] = 0x02;
    try testing.expectError(error.InvalidHandshakeType, parse(bad_type[0..encoded.len], .{}));

    var bad_len: [512]u8 = undefined;
    @memcpy(bad_len[0..encoded.len], encoded);
    bad_len[3] -= 1;
    try testing.expectError(error.InvalidHandshakeLength, parse(bad_len[0..encoded.len], .{}));

    var no_key_share: [512]u8 = undefined;
    @memcpy(no_key_share[0..encoded.len], encoded);
    var i: usize = 0;
    while (i + 1 < encoded.len) : (i += 1) {
        if (no_key_share[i] == 0x00 and no_key_share[i + 1] == 0x33) {
            no_key_share[i + 1] = 0x34;
            break;
        }
    }
    try testing.expect(i + 1 < encoded.len);
    try testing.expectError(error.MissingExtension, parse(no_key_share[0..encoded.len], .{}));
}

// RFC 8446 §4.1.2 — legacy_compression_methods must contain exactly one zero.
test "parse: rejects malformed compression methods" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});

    var empty_methods: [512]u8 = undefined;
    @memcpy(empty_methods[0..encoded.len], encoded);
    empty_methods[compression_len_offset] = 0;
    const empty_methods_msg = empty_methods[0..encoded.len];
    try testing.expectError(error.InvalidCompressionMethod, parse(empty_methods_msg, .{}));

    var extra_method: [512]u8 = undefined;
    @memcpy(extra_method[0..encoded.len], encoded);
    extra_method[compression_len_offset] = 2;
    // Claiming two methods with one present makes the parser read the next
    // field as a method; which check notices first depends on the advertised
    // cipher-suite count, so both are a rejection of this input.
    const extra_err = parse(extra_method[0..encoded.len], .{});
    try testing.expect(extra_err == error.InvalidCompressionMethod or
        extra_err == error.InvalidExtensionLength);

    var non_zero_method: [512]u8 = undefined;
    @memcpy(non_zero_method[0..encoded.len], encoded);
    non_zero_method[compression_method_offset] = 1;
    const non_zero_method_msg = non_zero_method[0..encoded.len];
    try testing.expectError(error.InvalidCompressionMethod, parse(non_zero_method_msg, .{}));
}

// RFC 8446 §4.2.7 — a server cannot negotiate a group absent from
// supported_groups.
test "parse: no shared supported group is rejected" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
    const msg = buf[0..encoded.len];

    // Rewrite every implemented group id to the unsupported secp521r1
    // codepoint. With .zero public key bytes these occurrences are
    // supported_groups/key_share ids.
    var i: usize = 0;
    while (i + 1 < msg.len) : (i += 1) {
        if (msg[i] == 0x00 and (msg[i + 1] == 0x1d or msg[i + 1] == 0x17)) {
            msg[i] = 0x00;
            msg[i + 1] = 0x19;
        }
    }
    try testing.expectError(error.UnsupportedKeyShare, parse(msg, .{}));
}

// RFC 8446 §4.2.8 — ClientHello must not contain duplicate KeyShareEntry groups.
test "parse: rejects duplicate x25519 key share entries" {
    const key_shares = [_]u8{ 0x00, 0x48 } ++
        [_]u8{ 0x00, 0x1d, 0x00, 0x20 } ++ @as([32]u8, @splat(0xaa)) ++
        [_]u8{ 0x00, 0x1d, 0x00, 0x20 } ++ @as([32]u8, @splat(0xbb));
    try testing.expectError(error.DuplicateKeyShare, parseKeyShare(&key_shares));
}

// RFC 8446 §4.2.8 / RFC 10024 §4.1 — a ClientHello may carry one share for
// each hybrid group. The server retains all of them so its preference, rather
// than the client's first hybrid entry, determines negotiation.
test "parseKeyShare: retains all RFC 10024 hybrid entries" {
    const shares_len = 3 * 4 + 1216 + 1249 + 1665;
    var encoded: [2 + shares_len]u8 = undefined;
    var w: wire.Writer = .init(&encoded);
    w.appendAssumeCapacity(u16, shares_len);

    w.appendAssumeCapacity(NamedGroup, .secp256r1_mlkem768);
    w.appendAssumeCapacity(u16, 1249);
    const p256_mlkem = w.reserveAssumeCapacity(1249);
    @memset(p256_mlkem, 0x11);
    p256_mlkem[0] = 0x04;

    w.appendAssumeCapacity(NamedGroup, .x25519_mlkem768);
    w.appendAssumeCapacity(u16, 1216);
    @memset(w.reserveAssumeCapacity(1216), 0x22);

    w.appendAssumeCapacity(NamedGroup, .secp384r1_mlkem1024);
    w.appendAssumeCapacity(u16, 1665);
    const p384_mlkem = w.reserveAssumeCapacity(1665);
    @memset(p384_mlkem, 0x33);
    p384_mlkem[0] = 0x04;

    const parsed = try parseKeyShare(w.buffered());
    try testing.expectEqual(@as(usize, 3), parsed.hybrid.len);
    try testing.expectEqual(.secp256r1_mlkem768, parsed.hybrid.get(0).group);
    try testing.expectEqual(.x25519_mlkem768, parsed.hybrid.get(1).group);
    try testing.expectEqual(.secp384r1_mlkem1024, parsed.hybrid.get(2).group);
}

// RFC 8446 §4.2.8 and draft-ietf-tls-mlkem §4.1 — initial negotiation ignores
// an unknown entry, but the framed count still includes it for ClientHello2.
test "parseKeyShare: counts unknown entries without retaining them" {
    const shares_len = 4 + 1184 + 4;
    var encoded: [2 + shares_len]u8 = undefined;
    var w: wire.Writer = .init(&encoded);
    w.appendAssumeCapacity(u16, shares_len);
    w.appendAssumeCapacity(NamedGroup, .mlkem768);
    w.appendAssumeCapacity(u16, 1184);
    @memset(w.reserveAssumeCapacity(1184), 0x44);
    const unknown: NamedGroup = @fromBackingInt(0x0200);
    w.appendAssumeCapacity(NamedGroup, unknown);
    w.appendAssumeCapacity(u16, 0);

    const parsed = try parseKeyShare(w.buffered());
    try testing.expectEqual(@as(u8, 2), parsed.entry_count);
    try testing.expectEqual(@as(usize, 1), parsed.kem.len);
    try testing.expectEqual(.mlkem768, parsed.kem.get(0).group);
}

test "encode: buffer too short" {
    var buf: [10]u8 = undefined;
    try testing.expectError(
        error.BufferTooShort,
        encode(&buf, try paramsForTest(.zero, .zero, null, &.{})),
    );
}

test "encode: server_name too long" {
    var buf: [512]u8 = undefined;
    const long_name: [:0]const u8 = &@as([254:0]u8, @splat('a'));
    const params = try paramsForTest(.zero, .zero, long_name, &.{});
    try testing.expectError(error.ServerNameTooLong, encode(&buf, params));
}

// Offsets into an encoded ClientHello with an empty session_id and the three
// fixed cipher suites: handshake_header(4) + legacy_version(2) + random(32) +
// session_id_len(1) + cipher_suites_len(2) + cipher_suites(6) = 47.
/// Offset of the compression-methods length byte; shifts with the advertised
/// cipher-suite count, like `extensions_len_offset`.
const compression_len_offset =
    handshake_header_len + 2 + 32 + 1 + (2 + cipher_suite_count * 2);
/// Offset of the single compression method byte, after its length.
const compression_method_offset = compression_len_offset + 1;
/// Offset of the extensions length field: handshake header, legacy_version,
/// random, the empty legacy_session_id, cipher_suites, then compression
/// methods. Derived rather than fixed, because the approved-only profile
/// advertises fewer cipher suites and shifts everything after them.
const extensions_len_offset =
    handshake_header_len + 2 + 32 + 1 + (2 + cipher_suite_count * 2) + 2;
const extensions_offset = extensions_len_offset + 2;

/// Byte offset of the extension entry (type field) for `wanted`, or null.
/// The PSK binder is computed over everything before the binders vector, so a
/// verifier needs the entry's position, not just its data.
pub fn extensionOffset(msg: []const u8, wanted: u16) ?usize {
    if (msg.len < extensions_offset) return null;
    var r: wire.Reader = .init(msg);
    r.assumeSkip(1 + 3 + 2 + 32);
    const session_id_len = r.assumeRead(u8);
    r.assumeSkip(session_id_len);
    const cipher_suites_len = r.assumeRead(u16);
    r.assumeSkip(cipher_suites_len);
    const compression_len = r.assumeRead(u8);
    r.assumeSkip(compression_len);
    const extensions_len = r.assumeRead(u16);
    const end = r.end + extensions_len;
    if (end > msg.len) return null;
    while (r.end + 4 <= end) {
        const offset = r.end;
        const current = r.assumeRead(u16);
        const ext_len = r.assumeRead(u16);
        if (r.end + ext_len > end) return null;
        if (current == wanted) return offset;
        r.assumeSkip(ext_len);
    }
    return null;
}

/// The raw extension_data for `wanted`, or null when the ClientHello does not
/// carry it. The slice borrows `msg`. Used by callers that require an
/// extension to be present (RFC 8446 §4.2: a server that requires one aborts
/// with `missing_extension`).
pub fn extension(msg: []const u8, wanted: u16) ?[]const u8 {
    if (msg.len < extensions_offset) return null;
    var r: wire.Reader = .init(msg);
    r.assumeSkip(1 + 3 + 2 + 32);
    const session_id_len = r.assumeRead(u8);
    r.assumeSkip(session_id_len);
    const cipher_suites_len = r.assumeRead(u16);
    r.assumeSkip(cipher_suites_len);
    const compression_len = r.assumeRead(u8);
    r.assumeSkip(compression_len);
    const extensions_len = r.assumeRead(u16);
    const end = r.end + extensions_len;
    if (end > msg.len) return null;
    while (r.end + 4 <= end) {
        const current = r.assumeRead(u16);
        const ext_len = r.assumeRead(u16);
        if (r.end + ext_len > end) return null;
        const data = r.assumeReadSlice(ext_len);
        if (current == wanted) return data;
    }
    return null;
}

test "extension: finds a caller-supplied extension and misses an absent one" {
    var buf: [1024]u8 = undefined;
    const keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x77)));
    const p256_keypair: p256.KeyPair = try .generateDeterministic(.init(@splat(0x88)));
    const extras = [_]extension_type.ExtraExtension{
        .{ .extension_type = 0x0039, .data = &.{ 0xaa, 0xbb } },
    };
    const msg = try encode(&buf, .{
        .random = .zero,
        .public_key = keypair.public_key,
        .public_key_p256 = p256_keypair.public_key,
        .extra_extensions = extras[0..],
    });
    try testing.expectEqualSlices(u8, &.{ 0xaa, 0xbb }, extension(msg, 0x0039).?);
    try testing.expectEqual(@as(?[]const u8, null), extension(msg, 0x0044));
}

fn findExtensionOffset(msg: []const u8, ext_type: ExtensionType) !usize {
    var r: wire.Reader = .init(msg);
    r.assumeSkip(1 + 3 + 2 + 32);
    const session_id_len = r.assumeRead(u8);
    r.assumeSkip(session_id_len);
    const cipher_suites_len = r.assumeRead(u16);
    r.assumeSkip(cipher_suites_len);
    const compression_len = r.assumeRead(u8);
    r.assumeSkip(compression_len);
    const extensions_len = r.assumeRead(u16);
    const extensions_end = r.end + extensions_len;
    while (r.end < extensions_end) {
        const offset = r.end;
        const current = r.assumeRead(ExtensionType);
        const ext_len = r.assumeRead(u16);
        if (current == ext_type) return offset;
        r.assumeSkip(ext_len);
    }
    return error.MissingExtension;
}

fn findExtension(msg: []u8, ext_type: ExtensionType) ![]u8 {
    const offset = try findExtensionOffset(msg, ext_type);
    const ext_len = memx.readInt(u16, msg[offset + 2 ..][0..2]);
    return msg[offset + 4 ..][0..ext_len];
}

// Append `ext` to the extension block of an encoded ClientHello, fixing the
// handshake body length (u24 at [1..4]) and extensions_len (u16) fields.
fn appendExtension(buf: []u8, encoded_len: usize, ext: []const u8) usize {
    @memcpy(buf[encoded_len..][0..ext.len], ext);
    const new_len = encoded_len + ext.len;
    const body_len = memx.readInt(u24, buf[1..4]) + @as(u24, @intCast(ext.len));
    memx.writeInt(u24, buf[1..4], body_len);
    const old_ext_len = memx.readInt(u16, buf[extensions_len_offset..][0..2]);
    const ext_len = old_ext_len + @as(u16, @intCast(ext.len));
    memx.writeInt(u16, buf[extensions_len_offset..][0..2], ext_len);
    return new_len;
}

// RFC 8446 §4.2 — "There MUST NOT be more than one extension of the same type in
// a given extension block." A duplicate supported_groups must be rejected, the
// same as the other recognized extensions.
test "parse: rejects duplicate supported_groups" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
    const dup_supported_groups = [_]u8{ 0x00, 0x0a, 0x00, 0x04, 0x00, 0x02, 0x00, 0x1d };
    const new_len = appendExtension(&buf, encoded.len, &dup_supported_groups);
    try testing.expectError(error.DuplicateExtension, parse(buf[0..new_len], .{}));
}

// RFC 8446 §4.1.4 — a ClientHello that supports X25519 but omits an X25519
// key_share is structurally valid input for server HelloRetryRequest.
test "parse: missing X25519 key share leaves public key null" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
    const key_share = try findExtension(buf[0..encoded.len], .key_share);
    // Rewrite key_share group x25519 (0x001d) to secp521r1 (0x0019), a named
    // but not-yet-implemented group, while leaving supported_groups unchanged.
    key_share[2] = 0x00;
    key_share[3] = 0x19;

    const parsed = try parse(buf[0..encoded.len], .{});
    try testing.expect(parsed.public_key == null);
}

// RFC 8446 §4.2 — duplicate recognized extensions are rejected.
test "parse: rejects duplicate signature_algorithms" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
    const dup_sig_algs = [_]u8{ 0x00, 0x0d, 0x00, 0x02, 0x00, 0x02 };
    const new_len = appendExtension(&buf, encoded.len, &dup_sig_algs);
    try testing.expectError(error.DuplicateExtension, parse(buf[0..new_len], .{}));
}

// RFC 8446 §4.2.3 — parse retains signature_algorithms_cert when present and
// falls back to signature_algorithms when omitted.
test "parse: retains signature_algorithms_cert and falls back when omitted" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
    const parsed = try parse(encoded, .{});
    try testing.expect(parsed.signature_schemes_cert != null);
    try testing.expectEqualSlices(
        u8,
        parsed.signature_schemes_cert.?,
        parsed.certificateSignatureSchemes(),
    );

    const ext_offset = try findExtensionOffset(encoded, .signature_algorithms_cert);
    const ext_data_len: usize = memx.readInt(u16, encoded[ext_offset + 2 ..][0..2]);
    const removed = ext_header_len + ext_data_len;
    @memmove(
        buf[ext_offset .. encoded.len - removed],
        buf[ext_offset + removed .. encoded.len],
    );
    const new_len = encoded.len - removed;
    const extensions_at = handshake_header_len + bodyFixedLen(cipher_suite_count) - 2;
    const extensions_len = memx.readInt(u16, buf[extensions_at..][0..2]);
    memx.writeInt(u16, buf[extensions_at..][0..2], extensions_len - @as(u16, @intCast(removed)));
    memx.writeInt(u24, buf[1..4], @intCast(new_len - handshake_header_len));

    const omitted = try parse(buf[0..new_len], .{});
    try testing.expectEqual(@as(?[]const u8, null), omitted.signature_schemes_cert);
    try testing.expectEqualSlices(
        u8,
        omitted.signature_schemes,
        omitted.certificateSignatureSchemes(),
    );
}

// RFC 8446 §4.2 — duplicate recognized extensions are rejected.
test "parse: rejects duplicate signature_algorithms_cert" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
    const dup_sig_algs_cert = [_]u8{ 0x00, 0x32, 0x00, 0x04, 0x00, 0x02, 0x04, 0x01 };
    const new_len = appendExtension(&buf, encoded.len, &dup_sig_algs_cert);
    try testing.expectError(error.DuplicateExtension, parse(buf[0..new_len], .{}));
}

fn expectDuplicateExtensionForTest(wanted: ExtensionType) !void {
    var buf: [1024]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, "example.test", &.{"h2"});
    _ = try parse(encoded, .{});
    const offset = try findExtensionOffset(encoded, wanted);
    const data_len: usize = memx.readInt(u16, encoded[offset + 2 ..][0..2]);
    const duplicate = encoded[offset..][0 .. ext_header_len + data_len];
    const len = appendExtension(&buf, encoded.len, duplicate);
    try testing.expectError(error.DuplicateExtension, parse(buf[0..len], .{}));
}

// RFC 8446 §4.2 — each extension type occurs at most once.
test "parse: rejects duplicate SNI" {
    try expectDuplicateExtensionForTest(.server_name);
}

// RFC 8446 §4.2 — each extension type occurs at most once.
test "parse: rejects duplicate ALPN" {
    try expectDuplicateExtensionForTest(.alpn);
}

// RFC 8446 §4.2 — each extension type occurs at most once.
test "parse: rejects duplicate supported_versions" {
    try expectDuplicateExtensionForTest(.supported_versions);
}

// RFC 8446 §4.2 — each extension type occurs at most once.
test "parse: rejects duplicate key_share extensions" {
    try expectDuplicateExtensionForTest(.key_share);
}

// RFC 8446 §4.2 — each extension type occurs at most once.
test "parse: rejects duplicate psk_key_exchange_modes" {
    try expectDuplicateExtensionForTest(.psk_key_exchange_modes);
}

// RFC 8446 §4.1.2 — a server MUST ignore unrecognized extensions in ClientHello.
// tls skips them; this pins that current behavior so a regression that started
// rejecting unknown extensions would be caught.
test "parse: ignores unknown extension" {
    var buf: [512]u8 = undefined;
    const encoded = try encodeForTest(&buf, .zero, .zero, null, &.{});
    // GREASE-style unknown extension type 0x5a5a with a 3-byte body.
    const unknown_ext = [_]u8{ 0x5a, 0x5a, 0x00, 0x03, 0xde, 0xad, 0xbe };
    const new_len = appendExtension(&buf, encoded.len, &unknown_ext);
    const parsed = try parse(buf[0..new_len], .{});
    try testing.expect(parsed.offersSuite(.aes_128_gcm_sha256));
}

// RFC 8446 §9.3 — endpoints ignore unrecognized parameters while still using
// recognized alternatives from the same vector.
test "parse: ignores unknown supported_groups entries" {
    // The list must still contain a group this build implements, so the
    // approved profile gets secp256r1 alongside the unknown entry.
    const groups = [_]u8{ 0x00, 0x06, 0x6a, 0x6a, 0x00, 0x17, 0x00, 0x1d };
    const parsed = try parseSupportedGroups(&groups);
    try testing.expect(parsed.contains(.secp256r1));
    try testing.expect(parsed.contains(.x25519));
}

// RFC 8446 §4.1.2 — ClientHello parse must never crash or panic on arbitrary
// wire input. Errors are expected; panics, OOB, or integer overflow are not.
fn fuzzParse(_: void, input: []const u8) anyerror!void {
    _ = parse(input, .{}) catch return;
}

test "fuzz: parse handles arbitrary input" {
    var seed_buf: [512]u8 = undefined;
    // Seed with a valid encoded ClientHello so the fuzzer starts from a
    // structurally plausible baseline and can explore truncation / mutation.
    const params = try paramsForTest(.zero, .zero, null, &.{});
    const seed = encode(&seed_buf, params) catch &seed_buf;
    try fuzz_compat.fuzzBytes(fuzzParse, {}, .{ .corpus = &.{seed} });
}

// RFC 8446 §4.1.2 — ClientHello2 after HelloRetryRequest contains only the
// selected group's key_share and echoes the cookie.
test "encodeRetry: first-flight group selected, no cookie" {
    const x_key: x25519.PublicKey = .init(@splat(0x11));
    var p_key: p256.PublicKey = .init(@splat(0x22));
    p_key.data[0] = 0x04;
    var p384_key: p384.PublicKey = .init(@splat(0x33));
    p384_key.data[0] = 0x04;

    var buf: [512]u8 = undefined;
    const encoded = try encodeRetry(&buf, .{
        .random = .zero,
        .x25519_public_key = x_key,
        .p256_public_key = p_key,
        .p384_public_key = p384_key,
        .selected_group = first_flight_group,
    });
    const parsed = try parse(encoded.msg, .{});

    // key_share must contain only the selected group's share.
    switch (first_flight_group) {
        .x25519 => {
            try testing.expectEqualSlices(u8, &x_key.data, parsed.public_key.?);
            try testing.expect(parsed.public_key_p256 == null);
        },
        .secp256r1 => {
            try testing.expectEqualSlices(u8, &p_key.data, parsed.public_key_p256.?);
            try testing.expect(parsed.public_key == null);
        },
        else => unreachable,
    }
    try testing.expect(parsed.public_key_p384 == null);

    // supported_groups must still advertise all three groups.
    try testing.expectEqual(include_x25519, parsed.groups.contains(.x25519));
    try testing.expect(parsed.groups.contains(.secp256r1));
    try testing.expect(parsed.groups.contains(.secp384r1));
}

// RFC 8446 §4.1.2, §4.2.8 — a group advertised in ClientHello1 but not keyed
// can be selected by HelloRetryRequest; ClientHello2 keeps the advertised set
// and carries that group's share.
test "encodeRetry: advertised_groups keeps an unshared group in the offer" {
    if (comptime !capabilities.supportsGroup(.client, .x25519_mlkem768))
        return error.SkipZigTest;
    const x_key: x25519.PublicKey = .init(@splat(0x11));
    var p_key: p256.PublicKey = .init(@splat(0x22));
    p_key.data[0] = 0x04;
    var kem_data: [1216]u8 = @splat(0x5a);
    var buf: [2048]u8 = undefined;
    const encoded = try encodeRetry(&buf, .{
        .random = .zero,
        .x25519_public_key = x_key,
        .p256_public_key = p_key,
        .selected_group = .x25519_mlkem768,
        .hybrid_groups = &.{.x25519_mlkem768},
        .hybrid_share = .{ .group = .x25519_mlkem768, .data = &kem_data },
        .advertised_groups = &.{ .x25519, .x25519_mlkem768 },
    });
    const parsed = try parse(encoded.msg, .{});
    try testing.expect(parsed.groups.contains(.x25519));
    try testing.expect(parsed.groups.contains(.x25519_mlkem768));
    try testing.expectEqual(@as(usize, 1), parsed.hybrid_key_shares.len);
    try testing.expectEqual(.x25519_mlkem768, parsed.hybrid_key_shares.get(0).group);
    try testing.expect(parsed.public_key == null);
}

// RFC 8446 §4.1.2, §4.2.9 — ClientHello2 preserves the PSK key-exchange mode
// offered in ClientHello1 rather than changing it during retry.
test "encodeRetry: preserves PSK key exchange mode" {
    const x_key: x25519.PublicKey = .init(@splat(0x11));
    var p_key: p256.PublicKey = .init(@splat(0x22));
    p_key.data[0] = 0x04;
    var buf: [1024]u8 = undefined;
    const encoded = try encodeRetry(&buf, .{
        .random = .zero,
        .x25519_public_key = x_key,
        .p256_public_key = p_key,
        .selected_group = first_flight_group,
        .psk = .{
            .identity = &.{0x01},
            .obfuscated_ticket_age = 7,
            .binder_len = 32,
            .mode = .psk_ke,
        },
    });
    const parsed = try parse(encoded.msg, .{});
    try testing.expectEqualSlices(
        u8,
        &.{@backingInt(PskKeyExchangeMode.psk_ke)},
        parsed.psk_key_exchange_modes.?,
    );
}

// RFC 8446 §4.1.4, §4.2.8 — ClientHello2 key_share uses the HRR selected group.
test "encodeRetry: secp256r1 selected, no cookie" {
    const x_key: x25519.PublicKey = .init(@splat(0x11));
    var p_key: p256.PublicKey = .init(@splat(0x22));
    p_key.data[0] = 0x04;
    var p384_key: p384.PublicKey = .init(@splat(0x33));
    p384_key.data[0] = 0x04;

    var buf: [512]u8 = undefined;
    const encoded = try encodeRetry(&buf, .{
        .random = .zero,
        .x25519_public_key = x_key,
        .p256_public_key = p_key,
        .p384_public_key = p384_key,
        .selected_group = .secp256r1,
    });
    const parsed = try parse(encoded.msg, .{});

    // key_share must contain only secp256r1.
    try testing.expect(parsed.public_key == null);
    try testing.expectEqualSlices(u8, &p_key.data, parsed.public_key_p256.?);

    // supported_groups must still advertise all three groups.
    try testing.expectEqual(include_x25519, parsed.groups.contains(.x25519));
    try testing.expect(parsed.groups.contains(.secp256r1));
    try testing.expect(parsed.groups.contains(.secp384r1));
}

// RFC 8446 §4.2.2 — the cookie from HelloRetryRequest is echoed in ClientHello2.
test "encodeRetry: includes cookie when provided" {
    const x_key: x25519.PublicKey = .init(@splat(0x11));
    var p_key: p256.PublicKey = .init(@splat(0x22));
    p_key.data[0] = 0x04;
    var p384_key: p384.PublicKey = .init(@splat(0x33));
    p384_key.data[0] = 0x04;
    const cookie = [_]u8{ 0xde, 0xad, 0xbe, 0xef };

    var buf: [512]u8 = undefined;
    const encoded = try encodeRetry(&buf, .{
        .random = .zero,
        .x25519_public_key = x_key,
        .p256_public_key = p_key,
        .p384_public_key = p384_key,
        .selected_group = first_flight_group,
        .cookie = &cookie,
    });

    // Verify the cookie extension is present by finding it in the encoded bytes.
    const ext = try findExtension(encoded.msg, .cookie);
    // cookie extension_data = u16 cookie_len || cookie bytes
    try testing.expectEqual(@as(u16, cookie.len), memx.readInt(u16, ext[0..2]));
    try testing.expectEqualSlices(u8, &cookie, ext[2..][0..cookie.len]);
}

// RFC 8446 §4.1.2 — ClientHello2 with SNI and ALPN preserves those extensions.
test "encodeRetry: preserves SNI and ALPN from ClientHello1" {
    const x_key: x25519.PublicKey = .init(@splat(0x11));
    var p_key: p256.PublicKey = .init(@splat(0x22));
    p_key.data[0] = 0x04;
    var p384_key: p384.PublicKey = .init(@splat(0x33));
    p384_key.data[0] = 0x04;

    var buf: [512]u8 = undefined;
    const encoded = try encodeRetry(&buf, .{
        .random = .zero,
        .x25519_public_key = x_key,
        .p256_public_key = p_key,
        .p384_public_key = p384_key,
        .selected_group = first_flight_group,
        .server_name = "example.com",
        .alpn_protocols = &.{"h2"},
    });
    const parsed = try parse(encoded.msg, .{});
    try testing.expectEqualStrings("example.com", parsed.server_name.?);
    try testing.expectEqualStrings("h2", parsed.selectAlpn(&.{"h2"}).?);
}

// RFC 8446 §4.2.8 — an unsupported selected group is rejected.
test "encodeRetry: rejects unsupported group" {
    var buf: [512]u8 = undefined;
    try testing.expectError(
        error.UnsupportedGroup,
        encodeRetry(&buf, .{
            .random = .zero,
            .x25519_public_key = .zero,
            .p256_public_key = .init(@splat(0)),
            .p384_public_key = .init(@splat(0)),
            .selected_group = .x25519_mlkem768,
        }),
    );
}

// RFC 10024 §4.1 — a configured retry share is local policy, while the
// selected group remains peer input.
test "encodeRetry: missing configured hybrid share is a policy error" {
    if (!capabilities.supportsHybridGroup(.client, .x25519_mlkem768))
        return error.SkipZigTest;

    var buf: [4096]u8 = undefined;
    try testing.expectError(
        error.InvalidHybridPolicy,
        encodeRetry(&buf, .{
            .random = .zero,
            .x25519_public_key = .zero,
            .p256_public_key = .init(@splat(0)),
            .selected_group = .x25519_mlkem768,
            .hybrid_groups = &.{.x25519_mlkem768},
        }),
    );
}

// RFC 10024 §4.1 — public hybrid encoders report malformed local policy
// through their explicit options error rather than a peer protocol error.
test "encode: rejects unknown share group without panic" {
    const unknown: NamedGroup = @fromBackingInt(0x1234);
    var buf: [4096]u8 = undefined;
    try testing.expectError(
        error.InvalidHybridPolicy,
        encode(&buf, .{
            .random = .zero,
            .public_key = .zero,
            .public_key_p256 = .init(@splat(0)),
            .hybrid_groups = &.{.x25519_mlkem768},
            .hybrid_share = .{ .group = unknown, .data = &.{} },
        }),
    );
}

// RFC 10024 §4.1 — KEM public key (1216 bytes for
// X25519MLKEM768) round-trips through encode → parse without corruption.
// This test is pure-Zig (no OpenSSL) and isolates the ClientHello wire path
// from the backend. It runs on all architectures to catch any struct-return /
// buffer.Array issues with large KEM key shares. See issue #65.
test "KEM key_share round-trip: ClientHello encode → parse preserves 1216-byte public key" {
    var original: [1216]u8 = undefined;
    for (&original, 0..) |*b, i| b.* = @intCast(i % 256);

    // Use a valid P-256 uncompressed point (0x04 prefix) so parseKeyShare
    // accepts the p256 share before reaching the KEM share.
    var p256_key: p256.PublicKey = .init(@splat(0));
    p256_key.data[0] = 0x04;

    const kem_share: KemShare = .{ .group = .x25519_mlkem768, .data = &original };
    var buf: [4096]u8 = undefined;
    // An approved-only build advertises no hybrid group, so the encoder
    // refuses one instead of building a flight with it.
    const params: EncodeParams = .{
        .random = .zero,
        .public_key = .init(@splat(0)),
        .public_key_p256 = p256_key,
        .hybrid_groups = &.{.x25519_mlkem768},
        .hybrid_share = kem_share,
    };
    if (comptime !capabilities.supportsHybridGroup(.client, .x25519_mlkem768)) {
        var small: [4096]u8 = undefined;
        try testing.expectError(error.HybridGroupUnavailable, encode(&small, params));
        return;
    }
    const encoded = try encode(&buf, params);
    const parsed = try parse(encoded, .{});
    try testing.expectEqual(@as(usize, 1), parsed.hybrid_key_shares.len);
    const kem = parsed.hybrid_key_shares.get(0);
    try testing.expectEqual(.x25519_mlkem768, kem.group);
    const parsed_data = kem.data;
    try testing.expectEqual(@as(usize, 1216), parsed_data.len);
    try testing.expectEqualSlices(u8, &original, parsed_data);
}

// draft-ietf-tls-mlkem §4.1 — one ClientHello can carry each standalone
// parameter set's exact encapsulation-key length, in configured offer order.
test "standalone KEM shares follow advertised order" {
    if (!capabilities.supportsKemGroup(.client, .mlkem768) or
        !capabilities.supportsKemGroup(.client, .mlkem1024)) return error.SkipZigTest;
    var public_768: [1184]u8 = @splat(0x11);
    var public_1024: [1568]u8 = @splat(0x22);
    var params = try paramsForTest(.zero, .zero, null, &.{});
    params.kem_groups = &.{ .mlkem768, .mlkem1024 };
    // Deliberately oppose the share and advertised orders. RFC 8446 §4.2.8
    // requires key_share to follow the latter, not the caller's array order.
    params.kem_shares = &.{
        .{ .group = .mlkem1024, .data = &public_1024 },
        .{ .group = .mlkem768, .data = &public_768 },
    };
    var buf: [8192]u8 = undefined;
    const encoded = try encode(&buf, params);
    const parsed = try parse(encoded, .{});
    try testing.expectEqual(@as(usize, 2), parsed.kem_key_shares.len);
    try testing.expectEqual(.mlkem768, parsed.kem_key_shares.get(0).group);
    try testing.expectEqual(.mlkem1024, parsed.kem_key_shares.get(1).group);
    try testing.expectEqualSlices(u8, &public_768, parsed.kem_key_shares.get(0).data);
    try testing.expectEqualSlices(u8, &public_1024, parsed.kem_key_shares.get(1).data);
}

// RFC 8446 §4.2.9 — psk_key_exchange_modes ext_data is a 1-byte list length
// followed by mode bytes. The list_len field is attacker-controlled; a value
// of 0xFF must be rejected by the `list_len + 1 != ext.len` check, not
// overflow u8 arithmetic before it. Regression for the #72 narrow-arithmetic
// class (audit S7): line ~930 evaluated `list_len + 1` in u8.
test "parse: psk_key_exchange_modes list_len 0xFF rejected without overflow" {
    // Minimal ClientHello carrying only psk_key_exchange_modes (0x002d)
    // with ext_len=2 and first byte 0xFF. The overflow triggers during the
    // extension loop before the required-extension checks at the end.
    var msg: [53]u8 = undefined;
    msg[0] = 0x01; // handshake type: client_hello
    // body length = 49 (everything after the 4-byte header)
    msg[1] = 0x00;
    msg[2] = 0x00;
    msg[3] = 49;
    msg[4] = 0x03;
    msg[5] = 0x03; // legacy_version TLS 1.2
    @memset(msg[6..38], 0xAA); // random (32 bytes)
    msg[38] = 0; // session_id len
    msg[39] = 0x00;
    msg[40] = 0x02; // cipher_suites len
    msg[41] = 0x13;
    msg[42] = 0x01; // TLS_AES_128_GCM_SHA256
    msg[43] = 1; // compression len
    msg[44] = 0; // null compression
    msg[45] = 0x00;
    msg[46] = 0x06; // extensions len = 6
    // psk_key_exchange_modes (0x002d), ext_len=2, list_len=0xFF, mode=0x01
    msg[47] = 0x00;
    msg[48] = 0x2d;
    msg[49] = 0x00;
    msg[50] = 0x02;
    msg[51] = 0xFF; // list_len = 0xFF → overflows u8 in `list_len + 1`
    msg[52] = 0x01;
    try testing.expectError(error.InvalidExtensionLength, parse(&msg, .{}));
}

// RFC 8446 §4.2 - a caller-supplied extension rides the ClientHello verbatim.
test "encode: extras are framed and parse back" {
    var buf: [1024]u8 = undefined;
    const keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x33)));
    const p256_keypair: p256.KeyPair = try .generateDeterministic(.init(@splat(0x55)));
    const extras = [_]extension_type.ExtraExtension{
        .{ .extension_type = 0x0039, .data = &.{ 0xde, 0xad, 0xbe, 0xef } },
    };
    const msg = try encode(&buf, .{
        .random = .zero,
        .public_key = keypair.public_key,
        .public_key_p256 = p256_keypair.public_key,
        .extra_extensions = &extras,
    });
    // The extension block ends with the caller's bytes, framed and unmodified.
    try testing.expectStringEndsWith(msg, &.{
        0x00, 0x39, 0x00, 0x04, 0xde, 0xad, 0xbe, 0xef,
    });
    // And the document still parses as a ClientHello.
    _ = try parse(msg, .{});
}

// RFC 9001 §8.2, RFC 8446 §4.1.2 — a listed extension comes back verbatim and in
// wire order, an unlisted one is still ignored, and `parse` keeps none.
test "parse: a listed extension is kept, an unlisted one ignored" {
    var buf: [1024]u8 = undefined;
    const keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x34)));
    const p256_keypair: p256.KeyPair = try .generateDeterministic(.init(@splat(0x56)));
    const sent = [_]extension_type.ExtraExtension{
        .{ .extension_type = 0x0039, .data = &.{ 0xde, 0xad, 0xbe, 0xef } },
        .{ .extension_type = 0x4469, .data = &.{0x01} },
    };
    const msg = try encode(&buf, .{
        .random = .zero,
        .public_key = keypair.public_key,
        .public_key_p256 = p256_keypair.public_key,
        .extra_extensions = &sent,
    });

    const allowed = [_]extension_type.ExtraExtension{
        .{ .extension_type = 0x0039, .data = &.{} },
    };
    var slots: [2]extension_type.ExtraExtension = undefined;
    var sink: extension_type.ExtensionSink = .init(&slots);
    const parsed = try parse(msg, .{
        .allowed_extensions = &allowed,
        .received = &sink,
    });
    try testing.expectEqual(@as(usize, 1), parsed.extensions.len);
    try testing.expectEqual(@as(u16, 0x0039), parsed.extensions[0].extension_type);
    try testing.expectEqualSlices(u8, &.{ 0xde, 0xad, 0xbe, 0xef }, parsed.extensions[0].data);

    // The bytes borrow the message rather than copy it.
    const data_at = @intFromPtr(parsed.extensions[0].data.ptr);
    try testing.expect(data_at >= @intFromPtr(msg.ptr));
    try testing.expect(data_at < @intFromPtr(msg.ptr) + msg.len);

    try testing.expectEqual(@as(usize, 0), (try parse(msg, .{})).extensions.len);

    // A listed type with no slot left is the caller's sizing error, not a drop.
    var no_slots: [0]extension_type.ExtraExtension = undefined;
    var full: extension_type.ExtensionSink = .init(&no_slots);
    try testing.expectError(error.ExtensionSinkFull, parse(msg, .{
        .allowed_extensions = &allowed,
        .received = &full,
    }));
}

// A caller-supplied extension may not shadow one the engine emits, and the PSK
// extension stays reserved so a resumption handshake can still append it last.
test "encode: reserved and duplicate extras are refused" {
    var buf: [1024]u8 = undefined;
    const keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x44)));
    const p256_keypair: p256.KeyPair = try .generateDeterministic(.init(@splat(0x66)));
    const reserved = [_]extension_type.ExtraExtension{
        .{ .extension_type = 0x002b, .data = &.{} },
    };
    try testing.expectError(error.ReservedExtension, encode(&buf, .{
        .random = .zero,
        .public_key = keypair.public_key,
        .public_key_p256 = p256_keypair.public_key,
        .extra_extensions = &reserved,
    }));
    const duplicated = [_]extension_type.ExtraExtension{
        .{ .extension_type = 0x0039, .data = &.{ 1, 2 } },
        .{ .extension_type = 0x0039, .data = &.{ 3, 4 } },
    };
    try testing.expectError(error.DuplicateExtension, encode(&buf, .{
        .random = .zero,
        .public_key = keypair.public_key,
        .public_key_p256 = p256_keypair.public_key,
        .extra_extensions = &duplicated,
    }));
}

// RFC 8446 §4.1.2, §6.2 — the extensions block must consume the message to
// exactly its end; trailing bytes are a decode_error, not ignored slack.
test "parse: rejects trailing bytes after the extensions block" {
    var buf: [1024]u8 = undefined;
    const keypair: x25519.KeyPair = try .generateDeterministic(.init(@splat(0x41)));
    const p256_keypair: p256.KeyPair = try .generateDeterministic(.init(@splat(0x42)));
    const msg = try encode(&buf, .{
        .random = .zero,
        .public_key = keypair.public_key,
        .public_key_p256 = p256_keypair.public_key,
    });
    var with_trailing: [1024]u8 = undefined;
    @memcpy(with_trailing[0..msg.len], msg);
    @memcpy(with_trailing[msg.len..][0..3], "XYZ");
    const total = msg.len + 3;
    const body_len: u24 = @intCast(total - 4);
    with_trailing[1] = @truncate(body_len >> 16);
    with_trailing[2] = @truncate(body_len >> 8);
    with_trailing[3] = @truncate(body_len);
    try testing.expectError(
        error.InvalidExtensionLength,
        parse(with_trailing[0..total], .{}),
    );
}

// RFC 8446 §4.1.2 — extra_extensions configured for the first flight must
// survive into ClientHello2 verbatim, and reserved/duplicate extras remain
// rejected by the retry encoder.
test "encodeRetry: frames extra_extensions and rejects reserved or duplicate ones" {
    const x_key: x25519.PublicKey = .init(@splat(0x11));
    var p_key: p256.PublicKey = .init(@splat(0x22));
    p_key.data[0] = 0x04;
    const extras = [_]extension_type.ExtraExtension{
        .{ .extension_type = 0x0039, .data = &.{ 0xde, 0xad, 0xbe, 0xef } },
    };
    var buf: [512]u8 = undefined;
    const encoded = try encodeRetry(&buf, .{
        .random = .zero,
        .x25519_public_key = x_key,
        .p256_public_key = p_key,
        // An approved-only build advertises no X25519, so use its leading
        // P-256 group; the extension assertions are independent of the group.
        .selected_group = first_flight_group,
        .extra_extensions = &extras,
    });
    try testing.expectEqualSlices(
        u8,
        &.{ 0xde, 0xad, 0xbe, 0xef },
        extension(encoded.msg, 0x0039).?,
    );
    _ = try parse(encoded.msg, .{});

    const reserved = [_]extension_type.ExtraExtension{
        .{ .extension_type = 0x0029, .data = "" },
    };
    try testing.expectError(error.ReservedExtension, encodeRetry(&buf, .{
        .random = .zero,
        .x25519_public_key = x_key,
        .p256_public_key = p_key,
        .selected_group = first_flight_group,
        .extra_extensions = &reserved,
    }));
    const duplicate = [_]extension_type.ExtraExtension{
        .{ .extension_type = 0x0039, .data = "a" },
        .{ .extension_type = 0x0039, .data = "b" },
    };
    try testing.expectError(error.DuplicateExtension, encodeRetry(&buf, .{
        .random = .zero,
        .x25519_public_key = x_key,
        .p256_public_key = p_key,
        .selected_group = first_flight_group,
        .extra_extensions = &duplicate,
    }));
}
