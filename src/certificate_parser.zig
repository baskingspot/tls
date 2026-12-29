//! X.509 certificate parser — tls-owned fork of Zig 0.15.2 std.crypto.Certificate.
//!
//! SPDX-License-Identifier: MIT
//! Copyright (c) Zig contributors
//! Source: https://github.com/ziglang/zig/blob/0.15.2/lib/std/crypto/Certificate.zig
//!
//! Local changes from upstream:
//! - Import std as a package module (`@import("std")`) instead of std-internal path.
//! - Bounds-check DER element parsing so malformed certificate lengths return
//!   CertificateFieldHasInvalidLength instead of panicking on out-of-bounds access.
//! - Name-constraints parsing and enforcement (RFC 5280 §4.2.1.10).
//! - DNS fallback to Common Name for name-constraint checking only; hostname
//!   verification uses DNS-ID subjectAltName entries (RFC 5280 §4.2.1.10).

const std = @import("std");
const crypto = std.crypto;
const assert = std.debug.assert;
const Io = std.Io;
const mem = std.mem;
const testing = std.testing;

/// Provider seam for ML-DSA, and for ECDSA P-256/SHA-256, P-384/SHA-384, and
/// P-521/SHA-512 verification, which route through the active backend's sign
/// seam.
const backend = @import("crypto");
const stdx = @import("stdx");

/// OS trust-store loading stays std-owned; tls owns X.509 parse-and-verify.
pub const Bundle = std.crypto.Certificate.Bundle;

buffer: []const u8,
index: u32,

pub const Version = enum { v1, v2, v3 };

pub const Algorithm = enum {
    sha1WithRSAEncryption,
    sha224WithRSAEncryption,
    sha256WithRSAEncryption,
    sha384WithRSAEncryption,
    sha512WithRSAEncryption,
    ecdsa_with_SHA224,
    ecdsa_with_SHA256,
    ecdsa_with_SHA384,
    ecdsa_with_SHA512,
    md2WithRSAEncryption,
    md5WithRSAEncryption,
    curveEd25519,
    rsassaPss_with_SHA256,
    rsassaPss_with_SHA384,
    rsassaPss_with_SHA512,
    /// RFC 9881 §2 — pure ML-DSA. The parameters field is absent and the
    /// algorithm hashes internally, so no digest is named here.
    ml_dsa_44,
    ml_dsa_65,
    ml_dsa_87,

    pub const map = std.StaticStringMap(Algorithm).initComptime(.{
        .{ &.{ 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x05 }, .sha1WithRSAEncryption },
        .{ &.{ 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B }, .sha256WithRSAEncryption },
        .{ &.{ 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0C }, .sha384WithRSAEncryption },
        .{ &.{ 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0D }, .sha512WithRSAEncryption },
        .{ &.{ 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0E }, .sha224WithRSAEncryption },
        .{ &.{ 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x01 }, .ecdsa_with_SHA224 },
        .{ &.{ 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02 }, .ecdsa_with_SHA256 },
        .{ &.{ 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x03 }, .ecdsa_with_SHA384 },
        .{ &.{ 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x04 }, .ecdsa_with_SHA512 },
        .{ &.{ 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x02 }, .md2WithRSAEncryption },
        .{ &.{ 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x04 }, .md5WithRSAEncryption },
        .{ &.{ 0x2B, 0x65, 0x70 }, .curveEd25519 },
        // RFC 9881 §2 — id-ML-DSA-44/65/87 (2.16.840.1.101.3.4.3.17/18/19).
        .{ &.{ 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x03, 0x11 }, .ml_dsa_44 },
        .{ &.{ 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x03, 0x12 }, .ml_dsa_65 },
        .{ &.{ 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x03, 0x13 }, .ml_dsa_87 },
    });

    pub fn Hash(comptime algorithm: Algorithm) type {
        return switch (algorithm) {
            .sha1WithRSAEncryption => crypto.hash.Sha1,
            .ecdsa_with_SHA224, .sha224WithRSAEncryption => crypto.hash.sha2.Sha224,
            .ecdsa_with_SHA256,
            .sha256WithRSAEncryption,
            .rsassaPss_with_SHA256,
            => crypto.hash.sha2.Sha256,
            .ecdsa_with_SHA384,
            .sha384WithRSAEncryption,
            .rsassaPss_with_SHA384,
            => crypto.hash.sha2.Sha384,
            .ecdsa_with_SHA512,
            .sha512WithRSAEncryption,
            .rsassaPss_with_SHA512,
            .curveEd25519,
            => crypto.hash.sha2.Sha512,
            .md2WithRSAEncryption => @compileError("unimplemented"),
            .md5WithRSAEncryption => crypto.hash.Md5,
            // FIPS 204 §5.2 — pure ML-DSA hashes the message internally; a
            // caller-visible digest would be HashML-DSA, which TLS does not use.
            .ml_dsa_44, .ml_dsa_65, .ml_dsa_87 => @compileError(
                "ML-DSA hashes internally; it has no external digest",
            ),
        };
    }
};

const AlgorithmCategory = enum {
    rsaEncryption,
    rsassa_pss,
    X9_62_id_ecPublicKey,
    curveEd25519,
    ml_dsa_44,
    ml_dsa_65,
    ml_dsa_87,

    pub const map = std.StaticStringMap(AlgorithmCategory).initComptime(.{
        .{ &.{ 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01 }, .rsaEncryption },
        .{ &.{ 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0A }, .rsassa_pss },
        .{ &.{ 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01 }, .X9_62_id_ecPublicKey },
        .{ &.{ 0x2B, 0x65, 0x70 }, .curveEd25519 },
        .{ &.{ 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x03, 0x11 }, .ml_dsa_44 },
        .{ &.{ 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x03, 0x12 }, .ml_dsa_65 },
        .{ &.{ 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x03, 0x13 }, .ml_dsa_87 },
    });
};

pub const Attribute = enum {
    commonName,
    serialNumber,
    countryName,
    localityName,
    stateOrProvinceName,
    streetAddress,
    organizationName,
    organizationalUnitName,
    postalCode,
    organizationIdentifier,
    pkcs9_emailAddress,
    domainComponent,

    pub const map = std.StaticStringMap(Attribute).initComptime(.{
        .{ &.{ 0x55, 0x04, 0x03 }, .commonName },
        .{ &.{ 0x55, 0x04, 0x05 }, .serialNumber },
        .{ &.{ 0x55, 0x04, 0x06 }, .countryName },
        .{ &.{ 0x55, 0x04, 0x07 }, .localityName },
        .{ &.{ 0x55, 0x04, 0x08 }, .stateOrProvinceName },
        .{ &.{ 0x55, 0x04, 0x09 }, .streetAddress },
        .{ &.{ 0x55, 0x04, 0x0A }, .organizationName },
        .{ &.{ 0x55, 0x04, 0x0B }, .organizationalUnitName },
        .{ &.{ 0x55, 0x04, 0x11 }, .postalCode },
        .{ &.{ 0x55, 0x04, 0x61 }, .organizationIdentifier },
        .{ &.{ 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x01 }, .pkcs9_emailAddress },
        .{ &.{ 0x09, 0x92, 0x26, 0x89, 0x93, 0xF2, 0x2C, 0x64, 0x01, 0x19 }, .domainComponent },
    });
};

const NamedCurve = enum {
    secp384r1,
    secp521r1,
    X9_62_prime256v1,

    pub const map = std.StaticStringMap(NamedCurve).initComptime(.{
        .{ &.{ 0x2B, 0x81, 0x04, 0x00, 0x22 }, .secp384r1 },
        .{ &.{ 0x2B, 0x81, 0x04, 0x00, 0x23 }, .secp521r1 },
        .{ &.{ 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07 }, .X9_62_prime256v1 },
    });

    pub fn Curve(comptime curve: NamedCurve) type {
        return switch (curve) {
            .X9_62_prime256v1 => crypto.ecc.P256,
            .secp384r1 => crypto.ecc.P384,
            .secp521r1 => @compileError("unimplemented"),
        };
    }
};

const ExtensionId = enum {
    subject_key_identifier,
    key_usage,
    private_key_usage_period,
    subject_alt_name,
    issuer_alt_name,
    basic_constraints,
    crl_number,
    certificate_policies,
    authority_key_identifier,
    msCertsrvCAVersion,
    commonName,
    ext_key_usage,
    crl_distribution_points,
    info_access,
    entrustVersInfo,
    enroll_certtype,
    pe_logotype,
    netscape_cert_type,
    netscape_comment,
    name_constraints,

    pub const map = std.StaticStringMap(ExtensionId).initComptime(.{
        .{ &.{ 0x55, 0x04, 0x03 }, .commonName },
        .{ &.{ 0x55, 0x1D, 0x01 }, .authority_key_identifier },
        .{ &.{ 0x55, 0x1D, 0x07 }, .subject_alt_name },
        .{ &.{ 0x55, 0x1D, 0x0E }, .subject_key_identifier },
        .{ &.{ 0x55, 0x1D, 0x0F }, .key_usage },
        .{ &.{ 0x55, 0x1D, 0x0A }, .basic_constraints },
        .{ &.{ 0x55, 0x1D, 0x10 }, .private_key_usage_period },
        .{ &.{ 0x55, 0x1D, 0x11 }, .subject_alt_name },
        .{ &.{ 0x55, 0x1D, 0x12 }, .issuer_alt_name },
        .{ &.{ 0x55, 0x1D, 0x13 }, .basic_constraints },
        .{ &.{ 0x55, 0x1D, 0x14 }, .crl_number },
        .{ &.{ 0x55, 0x1D, 0x1F }, .crl_distribution_points },
        .{ &.{ 0x55, 0x1D, 0x20 }, .certificate_policies },
        .{ &.{ 0x55, 0x1D, 0x23 }, .authority_key_identifier },
        .{ &.{ 0x55, 0x1D, 0x1E }, .name_constraints },
        .{ &.{ 0x55, 0x1D, 0x25 }, .ext_key_usage },
        .{ &.{ 0x2B, 0x06, 0x01, 0x04, 0x01, 0x82, 0x37, 0x15, 0x01 }, .msCertsrvCAVersion },
        .{ &.{ 0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x01, 0x01 }, .info_access },
        .{ &.{ 0x2A, 0x86, 0x48, 0x86, 0xF6, 0x7D, 0x07, 0x41, 0x00 }, .entrustVersInfo },
        .{ &.{ 0x2b, 0x06, 0x01, 0x04, 0x01, 0x82, 0x37, 0x14, 0x02 }, .enroll_certtype },
        .{ &.{ 0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x01, 0x0c }, .pe_logotype },
        .{ &.{ 0x60, 0x86, 0x48, 0x01, 0x86, 0xf8, 0x42, 0x01, 0x01 }, .netscape_cert_type },
        .{ &.{ 0x60, 0x86, 0x48, 0x01, 0x86, 0xf8, 0x42, 0x01, 0x0d }, .netscape_comment },
    });
};

pub const GeneralNameTag = enum(u5) {
    otherName = 0,
    rfc822Name = 1,
    dNSName = 2,
    x400Address = 3,
    directoryName = 4,
    ediPartyName = 5,
    uniformResourceIdentifier = 6,
    iPAddress = 7,
    registeredID = 8,
    _,
};

/// A string value from a certificate, with the ASN.1 type that encoded it.
///
/// The bytes are borrowed from the certificate buffer and are *not* decoded
/// text: call `write` to render them. Certificate text comes from whoever the
/// peer's chain says it is, so it is untrusted input. `write` escapes every
/// byte that could forge terminal or log output (C0 controls including
/// newline and ESC, DEL, and bytes that are not valid UTF-8), and renders an
/// encoding it cannot decode as `\xNN` escapes rather than guessing.
///
/// RFC 5280 §4.1.2.4.
pub const DirectoryString = struct {
    encoding: Encoding,
    bytes: []const u8,

    /// The ASN.1 string types a certificate's text fields can use.
    pub const Encoding = enum {
        utf8_string,
        printable_string,
        /// RFC 5280 requires this one of conforming CAs, but old ones emit it.
        ia5_string,
        /// T.61, whose mapping is a national variant minefield. Never guessed.
        teletex_string,
        /// UCS-2 in practice: two-byte big-endian code units.
        bmp_string,
        /// Four-byte big-endian code units.
        universal_string,
        /// Still legal in DirectoryString, still seen in old chains.
        numeric_string,
        visible_string,
        /// Any other tag, rendered as hex rather than as text.
        unrecognized,
    };

    /// The text types `write` renders as UTF-8. The rest are escaped.
    fn isText(encoding: Encoding) bool {
        return switch (encoding) {
            .utf8_string, .printable_string, .ia5_string, .numeric_string, .visible_string => true,
            .teletex_string, .bmp_string, .universal_string, .unrecognized => false,
        };
    }

    /// Write this value as UTF-8, with hostile bytes escaped.
    ///
    /// Not a round-trip format: the output is for a person or a log line, not
    /// for parsing back. A backslash is written as-is; what is escaped is only
    /// what could forge output.
    pub fn write(self: DirectoryString, w: *Io.Writer) Io.Writer.Error!void {
        if (DirectoryString.isText(self.encoding)) return writeEscapedUtf8(w, self.bytes);
        return switch (self.encoding) {
            .bmp_string => writeCodeUnits(w, self.bytes, .big),
            .universal_string => writeCodeUnits(w, self.bytes, .big32),
            .teletex_string, .unrecognized => writeEscapedBytes(w, self.bytes),
            // Excluded by `isText`, kept for the compiler's exhaustive check.
            .utf8_string, .printable_string, .ia5_string, .numeric_string, .visible_string => unreachable,
        };
    }
};

/// One AttributeTypeAndValue from a distinguished name (RFC 5280 §4.1.2.4).
///
/// `oid` is the attribute's object identifier as raw DER content bytes, kept so
/// an attribute this parser does not model is still reportable. `attribute` is
/// the modeled name, or null when the identifier is unknown.
///
/// A RelativeDistinguishedName that holds more than one attribute yields them
/// one after another with no grouping marker. That is deliberate: the only
/// thing a display needs is the values, and multi-valued RDNs are rare.
pub const NameEntry = struct {
    oid: []const u8,
    attribute: ?Attribute,
    value: DirectoryString,
};

/// Walks the AttributeTypeAndValues of a distinguished name, in wire order.
pub const NameIterator = struct {
    bytes: []const u8,
    /// The next RelativeDistinguishedName to enter, and the end of the Name.
    next_rdn: u32,
    name_end: u32,
    /// The next AttributeTypeAndValue in the current RDN, and where it ends.
    atav: u32,
    rdn_end: u32,

    pub const Error = der.Element.ParseError || ParseEnumError;

    pub fn init(bytes: []const u8) NameIterator {
        return .initRange(bytes, 0, @intCast(bytes.len));
    }

    fn initRange(bytes: []const u8, start: u32, end: u32) NameIterator {
        return .{
            .bytes = bytes,
            .next_rdn = start,
            .name_end = end,
            .atav = 0,
            .rdn_end = 0,
        };
    }

    /// Offsets rather than slices, so `parse` can walk the same code and still
    /// store the offsets the rest of the parser uses.
    const RawEntry = struct {
        oid: der.Element.Slice,
        attribute: ?Attribute,
        encoding: DirectoryString.Encoding,
        value: der.Element.Slice,
    };

    fn nextRaw(self: *NameIterator) Error!?RawEntry {
        while (self.atav == self.rdn_end) {
            if (self.next_rdn >= self.name_end) return null;
            const rdn = try der.Element.parse(self.bytes, self.next_rdn);
            self.next_rdn = rdn.slice.end;
            self.atav = rdn.slice.start;
            self.rdn_end = rdn.slice.end;
        }
        const atav = try der.Element.parse(self.bytes, self.atav);
        self.atav = atav.slice.end;
        const ty = try der.Element.parse(self.bytes, atav.slice.start);
        const val = try der.Element.parse(self.bytes, ty.slice.end);
        return .{
            .oid = ty.slice,
            // An identifier this parser does not name is still reportable; its
            // raw OID is in `oid`.
            .attribute = parseAttribute(self.bytes, ty) catch |err| switch (err) {
                error.CertificateHasUnrecognizedObjectId => null,
                else => |e| return e,
            },
            .encoding = directoryStringEncoding(val.identifier),
            .value = val.slice,
        };
    }

    pub fn next(self: *NameIterator) Error!?NameEntry {
        const raw = (try self.nextRaw()) orelse return null;
        return .{
            .oid = self.bytes[raw.oid.start..raw.oid.end],
            .attribute = raw.attribute,
            .value = .{
                .encoding = raw.encoding,
                .bytes = self.bytes[raw.value.start..raw.value.end],
            },
        };
    }
};

/// One entry of a subjectAltName GeneralNames sequence (RFC 5280 §4.2.1.6).
pub const GeneralName = struct {
    kind: GeneralNameTag,
    /// The value, still encoded as the certificate carried it. For `iPAddress`
    /// that is the address in network byte order, four octets for IPv4 and
    /// sixteen for IPv6. For `dNSName` it is the name. Nothing is decoded.
    value: []const u8,
};

/// Walks the GeneralNames of a subjectAltName extension in wire order.
pub const SanIterator = struct {
    bytes: []const u8,
    index: u32,
    end: u32,

    pub fn next(self: *SanIterator) der.Element.ParseError!?GeneralName {
        while (self.index < self.end) {
            const name = try der.Element.parse(self.bytes, self.index);
            self.index = name.slice.end;
            if (name.identifier.class != .context_specific) continue;
            return .{
                .kind = @fromBackingInt(@backingInt(name.identifier.tag)),
                .value = self.bytes[name.slice.start..name.slice.end],
            };
        }
        return null;
    }
};

pub const WorkloadUriError = error{InvalidWorkloadUri};

/// A validated workload URI borrowed from the input. No bytes are copied.
pub const WorkloadUri = struct {
    scheme: []const u8,
    trust_domain: []const u8,
    path: []const u8,
};

fn validWorkloadScheme(scheme: []const u8) bool {
    if (scheme.len == 0 or !std.ascii.isAlphabetic(scheme[0])) return false;
    for (scheme[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') return false;
    }
    return true;
}

fn validWorkloadTrustDomain(trust_domain: []const u8) bool {
    if (trust_domain.len == 0 or trust_domain.len > 253) return false;
    if (trust_domain[0] == '.' or trust_domain[trust_domain.len - 1] == '.') return false;
    if (mem.find(u8, trust_domain, "..") != null) return false;
    for (trust_domain) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '.' and c != '_') return false;
    }
    return true;
}

fn validateWorkloadPath(path: []const u8) WorkloadUriError!void {
    if (path.len == 0) return;
    var segments = mem.splitScalar(u8, path[1..], '/');
    while (segments.next()) |segment| {
        if (segment.len == 0) return error.InvalidWorkloadUri;
        if (mem.eql(u8, segment, ".") or mem.eql(u8, segment, ".."))
            return error.InvalidWorkloadUri;
        for (segment) |c| {
            if (c < 0x21 or c > 0x7e) return error.InvalidWorkloadUri;
            if (c == '%' or c == '*' or c == '?' or c == '#') return error.InvalidWorkloadUri;
        }
    }
}

/// Validate service-mux-01 §3.3 workload URI syntax without allocation.
/// The scheme and trust domain are exact byte strings. The path is optional,
/// but every present segment is non-empty and has no dot or percent-encoded form.
pub fn validateWorkloadUri(uri: []const u8) WorkloadUriError!WorkloadUri {
    if (uri.len == 0 or uri.len > 2048) return error.InvalidWorkloadUri;
    const separator = mem.find(u8, uri, "://") orelse return error.InvalidWorkloadUri;
    const scheme = uri[0..separator];
    if (!validWorkloadScheme(scheme)) return error.InvalidWorkloadUri;
    const rest = uri[separator + 3 ..];
    const slash = mem.findScalar(u8, rest, '/');
    const trust_domain = if (slash) |index| rest[0..index] else rest;
    if (!validWorkloadTrustDomain(trust_domain)) return error.InvalidWorkloadUri;
    const path = if (slash) |index| rest[index..] else "";
    try validateWorkloadPath(path);
    return .{ .scheme = scheme, .trust_domain = trust_domain, .path = path };
}

/// Match an exact workload URI or a whole-path-segment prefix. Invalid URIs,
/// wildcards, different schemes, and different trust domains never match.
pub fn matchWorkloadUriPrefix(uri: []const u8, prefix: []const u8) bool {
    const candidate = validateWorkloadUri(uri) catch return false;
    const allowed = validateWorkloadUri(prefix) catch return false;
    if (!mem.eql(u8, candidate.scheme, allowed.scheme)) return false;
    if (!mem.eql(u8, candidate.trust_domain, allowed.trust_domain)) return false;
    if (candidate.path.len < allowed.path.len) return false;
    if (!mem.eql(u8, candidate.path[0..allowed.path.len], allowed.path)) return false;
    if (candidate.path.len == allowed.path.len) return true;
    return candidate.path[allowed.path.len] == '/';
}

/// The ASN.1 type a Name value was encoded with.
///
/// RFC 5280 §4.1.2.4 defines DirectoryString as a CHOICE over six of these;
/// IA5String and the rest reach the same fields from older profiles.
fn directoryStringEncoding(identifier: der.Identifier) DirectoryString.Encoding {
    if (identifier.class != .universal) return .unrecognized;
    return switch (@backingInt(identifier.tag)) {
        12 => .utf8_string,
        18 => .numeric_string,
        19 => .printable_string,
        20 => .teletex_string,
        22 => .ia5_string,
        26 => .visible_string,
        28 => .universal_string,
        30 => .bmp_string,
        else => .unrecognized,
    };
}

/// Write text as UTF-8, escaping anything that could forge terminal or log
/// output: C0 controls (newline and ESC included), DEL, and bytes that are not
/// valid UTF-8.
fn writeEscapedUtf8(w: *Io.Writer, bytes: []const u8) Io.Writer.Error!void {
    var rest = bytes;
    while (rest.len != 0) {
        const len = std.unicode.utf8ByteSequenceLength(rest[0]) catch {
            try writeEscapedByte(w, rest[0]);
            rest = rest[1..];
            continue;
        };
        if (rest.len < len) {
            try writeEscapedByte(w, rest[0]);
            rest = rest[1..];
            continue;
        }
        const code_point = std.unicode.utf8Decode(rest[0..len]) catch {
            try writeEscapedByte(w, rest[0]);
            rest = rest[1..];
            continue;
        };
        try writeCodePoint(w, code_point);
        rest = rest[len..];
    }
}

/// Write every byte as `\xNN`. Used for an encoding this parser will not
/// guess at, so the bytes are shown without being interpreted.
fn writeEscapedBytes(w: *Io.Writer, bytes: []const u8) Io.Writer.Error!void {
    for (bytes) |byte| try writeEscapedByte(w, byte);
}

const CodeUnitSize = enum { big, big32 };

/// Write big-endian UTF-16 or UTF-32 code units as UTF-8.
fn writeCodeUnits(
    w: *Io.Writer,
    bytes: []const u8,
    comptime size: CodeUnitSize,
) Io.Writer.Error!void {
    const width: usize = if (size == .big) 2 else 4;
    var i: usize = 0;
    while (i + width <= bytes.len) : (i += width) {
        var unit: u32 = 0;
        for (bytes[i..][0..width]) |byte| unit = (unit << 8) | byte;
        if (size == .big) {
            // RFC 2781 surrogate pairs. A lone surrogate is not a code point;
            // show the unit rather than invent one.
            if (unit >= 0xd800 and unit <= 0xdbff) {
                if (i + 4 <= bytes.len) {
                    var low: u32 = 0;
                    for (bytes[i + 2 ..][0..2]) |byte| low = (low << 8) | byte;
                    if (low >= 0xdc00 and low <= 0xdfff) {
                        const code_point = 0x10000 +
                            ((unit - 0xd800) << 10) + (low - 0xdc00);
                        try writeCodePoint(w, code_point);
                        i += 2;
                        continue;
                    }
                }
                try writeEscapedBytes(w, bytes[i..][0..2]);
                continue;
            }
            if (unit >= 0xdc00 and unit <= 0xdfff) {
                try writeEscapedBytes(w, bytes[i..][0..2]);
                continue;
            }
        }
        try writeCodePoint(w, unit);
    }
    // A trailing partial code unit is malformed; show its bytes.
    if (i != bytes.len) try writeEscapedBytes(w, bytes[i..]);
}

/// One code point, escaped when it is not printable.
fn writeCodePoint(w: *Io.Writer, code_point: u32) Io.Writer.Error!void {
    if (code_point < 0x20 or code_point == 0x7f) return writeEscapedCodePoint(w, code_point);
    var buf: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(@intCast(code_point), &buf) catch {
        return writeEscapedCodePoint(w, code_point);
    };
    try w.writeAll(buf[0..len]);
}

fn writeEscapedByte(w: *Io.Writer, byte: u8) Io.Writer.Error!void {
    try writeEscapedCodePoint(w, byte);
}

fn writeEscapedCodePoint(w: *Io.Writer, code_point: u32) Io.Writer.Error!void {
    const digits = "0123456789abcdef";
    var out: [6]u8 = undefined;
    if (code_point < 0x100) {
        out = .{ '\\', 'x', digits[code_point >> 4], digits[code_point & 0xf], 0, 0 };
        return w.writeAll(out[0..4]);
    }
    // Above a byte this can only come from a wide encoding; U+XXXX is enough to
    // identify it and still cannot forge output.
    out = .{
        '\\',
        'u',
        digits[(code_point >> 12) & 0xf],
        digits[(code_point >> 8) & 0xf],
        digits[(code_point >> 4) & 0xf],
        digits[code_point & 0xf],
    };
    try w.writeAll(out[0..6]);
}

pub const Parsed = struct {
    certificate: Certificate,
    issuer_slice: Slice,
    subject_slice: Slice,
    common_name_slice: Slice,
    signature_slice: Slice,
    signature_algorithm: Algorithm,
    pub_key_algo: PubKeyAlgo,
    pub_key_slice: Slice,
    message_slice: Slice,
    subject_alt_name_slice: Slice,
    key_usage_slice: Slice,
    ext_key_usage_slice: Slice,
    name_constraints_slice: Slice,
    name_constraints_critical: bool,
    is_ca: bool,
    basic_constraints_path_len: ?u8,
    validity: Validity,
    version: Version,

    /// A parsed certificate with the policy fields at their defaults: not a
    /// CA and no basicConstraints path length.
    pub fn init(
        certificate: Certificate,
        issuer_slice: Slice,
        subject_slice: Slice,
        common_name_slice: Slice,
        signature_slice: Slice,
        signature_algorithm: Algorithm,
        pub_key_algo: PubKeyAlgo,
        pub_key_slice: Slice,
        message_slice: Slice,
        subject_alt_name_slice: Slice,
        key_usage_slice: Slice,
        ext_key_usage_slice: Slice,
        name_constraints_slice: Slice,
        name_constraints_critical: bool,
        validity: Validity,
        version: Version,
    ) Parsed {
        return .{
            .certificate = certificate,
            .issuer_slice = issuer_slice,
            .subject_slice = subject_slice,
            .common_name_slice = common_name_slice,
            .signature_slice = signature_slice,
            .signature_algorithm = signature_algorithm,
            .pub_key_algo = pub_key_algo,
            .pub_key_slice = pub_key_slice,
            .message_slice = message_slice,
            .subject_alt_name_slice = subject_alt_name_slice,
            .key_usage_slice = key_usage_slice,
            .ext_key_usage_slice = ext_key_usage_slice,
            .name_constraints_slice = name_constraints_slice,
            .name_constraints_critical = name_constraints_critical,
            .is_ca = false,
            .basic_constraints_path_len = null,
            .validity = validity,
            .version = version,
        };
    }

    pub const PubKeyAlgo = union(AlgorithmCategory) {
        rsaEncryption: void,
        rsassa_pss: ?PssParameters,
        X9_62_id_ecPublicKey: NamedCurve,
        curveEd25519: void,
        ml_dsa_44: void,
        ml_dsa_65: void,
        ml_dsa_87: void,
    };

    pub const Validity = struct {
        not_before: u64,
        not_after: u64,
    };

    pub const Slice = der.Element.Slice;

    fn slice(p: Parsed, s: Slice) []const u8 {
        return p.certificate.buffer[s.start..s.end];
    }

    pub fn issuer(p: Parsed) []const u8 {
        return p.slice(p.issuer_slice);
    }

    pub fn subject(p: Parsed) []const u8 {
        return p.slice(p.subject_slice);
    }

    fn commonName(p: Parsed) []const u8 {
        return p.slice(p.common_name_slice);
    }

    fn signature(p: Parsed) []const u8 {
        return p.slice(p.signature_slice);
    }

    pub fn pubKey(p: Parsed) []const u8 {
        return p.slice(p.pub_key_slice);
    }

    fn message(p: Parsed) []const u8 {
        return p.slice(p.message_slice);
    }

    fn subjectAltName(p: Parsed) []const u8 {
        return p.slice(p.subject_alt_name_slice);
    }

    /// Every AttributeTypeAndValue in the subject, in wire order.
    ///
    /// Values are borrowed and still encoded; render each with
    /// `DirectoryString.write`. See `NameEntry` for what a single entry holds.
    pub fn subjectAttributes(p: Parsed) NameIterator {
        const name = p.subject();
        return .init(name);
    }

    /// Every AttributeTypeAndValue in the issuer, in wire order.
    pub fn issuerAttributes(p: Parsed) NameIterator {
        const name = p.issuer();
        return .init(name);
    }

    pub const SanIteratorError = der.Element.ParseError || error{
        CertificateFieldHasWrongDataType,
    };

    pub const SingleUriSanError = SanIteratorError || error{
        MissingUriSan,
        MultipleUriSans,
    };

    /// The subjectAltName entries as the certificate carries them, or an empty
    /// iterator when the extension is absent.
    ///
    /// The extension's GeneralNames SEQUENCE is unwrapped here, so a caller
    /// never handles the container. Values are not decoded: a `dNSName` is its
    /// bytes and an `iPAddress` is its address bytes, four for IPv4 and
    /// sixteen for IPv6 (RFC 5280 §4.2.1.6).
    pub fn subjectAltNames(p: Parsed) SanIteratorError!SanIterator {
        const san = p.subjectAltName();
        if (san.len == 0) return .{ .bytes = san, .index = 0, .end = 0 };
        const names = try der.Element.parse(san, 0);
        if (names.identifier.class != .universal or
            names.identifier.tag != .sequence or
            names.identifier.pc != .constructed)
            return error.CertificateFieldHasWrongDataType;
        return .{ .bytes = san, .index = names.slice.start, .end = names.slice.end };
    }

    /// Return the lone uniformResourceIdentifier SAN, borrowed from the leaf.
    /// Zero and multiple URI SANs are errors (RFC 5280 §4.2.1.6).
    pub fn singleUriSan(p: Parsed) SingleUriSanError![]const u8 {
        var names = try p.subjectAltNames();
        var found: ?[]const u8 = null;
        while (try names.next()) |name| {
            if (name.kind != .uniformResourceIdentifier) continue;
            if (found != null) return error.MultipleUriSans;
            found = name.value;
        }
        return found orelse error.MissingUriSan;
    }

    fn keyUsage(p: Parsed) []const u8 {
        return p.slice(p.key_usage_slice);
    }

    fn extKeyUsage(p: Parsed) []const u8 {
        return p.slice(p.ext_key_usage_slice);
    }

    pub fn nameConstraints(p: Parsed) []const u8 {
        return p.slice(p.name_constraints_slice);
    }

    pub const NameConstraintError = der.Element.ParseError || error{
        CertificateFieldHasWrongDataType,
        CertificateNameConstraintViolation,
        CertificateNameConstraintUnsupported,
    };

    const NameConstraintName = struct {
        tag: GeneralNameTag,
        value: []const u8,
    };

    /// RFC 5280 §4.2.1.10 — a CA's Name Constraints extension restricts all
    /// supported GeneralName values in subordinate certificates.
    pub fn verifyNameConstraints(ca: Parsed, subordinate: Parsed) NameConstraintError!void {
        if (ca.nameConstraints().len == 0) return;
        if (ca.name_constraints_critical) try ca.verifyNameConstraintSupport();

        const subject_alt_name = subordinate.subjectAltName();
        if (subject_alt_name.len == 0) {
            const common_name = subordinate.commonName();
            if (common_name.len != 0) {
                try ca.verifyNameConstraintName(.{ .tag = .dNSName, .value = common_name });
            }
            return;
        }

        const general_names = try der.Element.parse(subject_alt_name, 0);
        if (general_names.identifier.class != .universal or general_names.identifier.tag != .sequence)
            return error.CertificateFieldHasWrongDataType;

        var name_i = general_names.slice.start;
        while (name_i < general_names.slice.end) {
            const general_name = try der.Element.parse(subject_alt_name, name_i);
            name_i = general_name.slice.end;
            const name = try supportedGeneralName(subject_alt_name, general_name) orelse continue;
            try ca.verifyNameConstraintName(name);
        }
    }

    fn verifyNameConstraintSupport(ca: Parsed) NameConstraintError!void {
        const extension = ca.nameConstraints();
        const sequence = try der.Element.parse(extension, 0);
        if (sequence.identifier.class != .universal or sequence.identifier.tag != .sequence)
            return error.CertificateFieldHasWrongDataType;

        var field_i = sequence.slice.start;
        while (field_i < sequence.slice.end) {
            const field = try der.Element.parse(extension, field_i);
            field_i = field.slice.end;
            if (field.identifier.class != .context_specific) return error.CertificateFieldHasWrongDataType;
            switch (@backingInt(field.identifier.tag)) {
                0, 1 => {},
                else => return error.CertificateFieldHasWrongDataType,
            }

            const subtrees = try nameConstraintSubtrees(extension, field);
            var subtree_i = subtrees.start;
            while (subtree_i < subtrees.end) {
                const subtree = try der.Element.parse(extension, subtree_i);
                subtree_i = subtree.slice.end;
                _ = try parseGeneralSubtree(extension, subtree);
            }
        }
    }

    const PermittedConstraint = enum { none_seen, seen_unmatched, seen_matched };

    const ConstraintState = struct {
        permitted: PermittedConstraint = .none_seen,
    };

    fn verifyNameConstraintName(ca: Parsed, name: NameConstraintName) NameConstraintError!void {
        const extension = ca.nameConstraints();
        const sequence = try der.Element.parse(extension, 0);
        if (sequence.identifier.class != .universal or sequence.identifier.tag != .sequence)
            return error.CertificateFieldHasWrongDataType;

        var state: ConstraintState = .{};
        var field_i = sequence.slice.start;
        while (field_i < sequence.slice.end) {
            const field = try der.Element.parse(extension, field_i);
            field_i = field.slice.end;
            if (field.identifier.class != .context_specific) return error.CertificateFieldHasWrongDataType;

            switch (@backingInt(field.identifier.tag)) {
                0 => try ca.checkNameConstraintSubtrees(extension, field, name, .permitted, &state),
                1 => try ca.checkNameConstraintSubtrees(extension, field, name, .excluded, &state),
                else => return error.CertificateFieldHasWrongDataType,
            }
        }

        if (state.permitted == .seen_unmatched) return error.CertificateNameConstraintViolation;
    }

    const ConstraintKind = enum { permitted, excluded };

    fn checkNameConstraintSubtrees(
        ca: Parsed,
        extension: []const u8,
        field: der.Element,
        name: NameConstraintName,
        kind: ConstraintKind,
        state: *ConstraintState,
    ) NameConstraintError!void {
        const subtrees = try nameConstraintSubtrees(extension, field);
        var subtree_i = subtrees.start;
        while (subtree_i < subtrees.end) {
            const subtree = try der.Element.parse(extension, subtree_i);
            subtree_i = subtree.slice.end;
            const constraint = parseGeneralSubtree(extension, subtree) catch |err| switch (err) {
                error.CertificateNameConstraintUnsupported => {
                    if (ca.name_constraints_critical) return err;
                    continue;
                },
                else => |e| return e,
            };
            if (constraint.tag != name.tag) continue;

            const matches = try nameMatchesConstraint(name, constraint);
            switch (kind) {
                .permitted => if (matches) {
                    state.permitted = .seen_matched;
                } else if (state.permitted == .none_seen) {
                    state.permitted = .seen_unmatched;
                },
                .excluded => if (matches or
                    (name.tag == .dNSName and
                        wildcardIntersectsExcluded(name.value, constraint.value)))
                    return error.CertificateNameConstraintViolation,
            }
        }
    }

    fn nameConstraintSubtrees(
        _: []const u8,
        field: der.Element,
    ) NameConstraintError!der.Element.Slice {
        if (field.slice.start == field.slice.end) return error.CertificateFieldHasInvalidLength;
        return field.slice;
    }

    fn parseGeneralSubtree(
        extension: []const u8,
        subtree: der.Element,
    ) NameConstraintError!NameConstraintName {
        if (subtree.identifier.class != .universal or subtree.identifier.tag != .sequence)
            return error.CertificateFieldHasWrongDataType;
        const base = try der.Element.parse(extension, subtree.slice.start);
        var option_i = base.slice.end;
        while (option_i < subtree.slice.end) {
            const option = try der.Element.parse(extension, option_i);
            option_i = option.slice.end;
            if (option.identifier.class != .context_specific)
                return error.CertificateFieldHasWrongDataType;
            switch (@backingInt(option.identifier.tag)) {
                0 => if (!baseDistanceIsZero(extension[option.slice.start..option.slice.end]))
                    return error.CertificateNameConstraintUnsupported,
                1 => return error.CertificateNameConstraintUnsupported,
                else => return error.CertificateFieldHasWrongDataType,
            }
        }
        return (try supportedGeneralName(
            extension,
            base,
        )) orelse error.CertificateNameConstraintUnsupported;
    }

    fn supportedGeneralName(
        bytes: []const u8,
        elem: der.Element,
    ) NameConstraintError!?NameConstraintName {
        if (elem.identifier.class != .context_specific) return error.CertificateFieldHasWrongDataType;
        const tag: GeneralNameTag = @fromBackingInt(@backingInt(elem.identifier.tag));
        return switch (tag) {
            .rfc822Name,
            .dNSName,
            .uniformResourceIdentifier,
            .iPAddress,
            => .{ .tag = tag, .value = bytes[elem.slice.start..elem.slice.end] },
            else => null,
        };
    }

    fn nameMatchesConstraint(
        name: NameConstraintName,
        constraint: NameConstraintName,
    ) NameConstraintError!bool {
        return switch (name.tag) {
            .dNSName => dnsNameInSubtree(name.value, constraint.value),
            .rfc822Name => emailNameInSubtree(name.value, constraint.value),
            .uniformResourceIdentifier => uriNameInSubtree(name.value, constraint.value),
            .iPAddress => ipAddressInSubtree(name.value, constraint.value),
            else => false,
        };
    }

    // RFC 5280 §4.2.1.10 — rfc822Name constraints are defined only as
    // mailbox, host, or leading-dot domain forms, and URI constraints as
    // fully qualified host/domain forms; neither admits a zero-length
    // match-all, so only dnsNameInSubtree treats an empty constraint as
    // matching every name (OpenSSL nc_email/nc_uri agree: no empty check).
    fn dnsNameInSubtree(name_raw: []const u8, subtree_raw: []const u8) bool {
        const name = trimTrailingDot(name_raw);
        const subtree = trimTrailingDot(subtree_raw);
        // RFC 5280 §4.2.1.10: any DNS name constructible by adding zero or
        // more labels to the left of the constraint satisfies it, so a
        // zero-length dNSName constraint matches every DNS name (#154;
        // OpenSSL nc_dns: "Empty matches everything").
        if (subtree.len == 0) return true;
        if (name.len == 0) return false;

        if (subtree[0] == '.') return asciiEndsWithIgnoreCase(name, subtree);
        if (std.ascii.eqlIgnoreCase(name, subtree)) return true;
        return name.len > subtree.len and
            name[name.len - subtree.len - 1] == '.' and
            asciiEndsWithIgnoreCase(name, subtree);
    }

    /// A wildcard dNSName SAN covers every single-label name under its
    /// suffix, so an excluded subtree intersects it when the constraint is
    /// the suffix, an ancestor of the suffix, or exactly one label below it
    /// (#156; the Go CVE-2025-61727 class — OpenSSL 3.6.5 compares the '*'
    /// label literally and still accepts such a chain, verified locally with
    /// `openssl verify` on an excluded secret.example.com vs SAN
    /// *.example.com chain, so tls deliberately diverges here).
    fn wildcardIntersectsExcluded(name_raw: []const u8, subtree_raw: []const u8) bool {
        const name = trimTrailingDot(name_raw);
        if (name.len <= 2 or !mem.startsWith(u8, name, "*.")) return false;
        const suffix = name[2..];
        var sub = trimTrailingDot(subtree_raw);
        if (sub.len == 0) return true;
        if (sub[0] == '.') sub = sub[1..];
        // The constraint is the wildcard suffix or one of its ancestors.
        if (dnsNameInSubtree(suffix, sub)) return true;
        // The constraint is exactly one label below the suffix: a host the
        // wildcard covers.
        const dot = mem.indexOfScalar(u8, sub, '.') orelse return false;
        return std.ascii.eqlIgnoreCase(sub[dot + 1 ..], suffix);
    }

    fn emailNameInSubtree(name: []const u8, subtree: []const u8) bool {
        if (mem.indexOfScalar(u8, subtree, '@')) |subtree_at| {
            // Exact mailbox constraint: "user@host" matches only that address.
            const name_at = mem.lastIndexOfScalar(u8, name, '@') orelse return false;
            return mem.eql(u8, name[0..name_at], subtree[0..subtree_at]) and
                std.ascii.eqlIgnoreCase(name[name_at + 1 ..], subtree[subtree_at + 1 ..]);
        }
        // Host-only constraint. RFC 5280 §4.2.1.10: a bare host (no leading
        // '.') is an exact host match; a leading '.' matches any subdomain.
        const at = mem.lastIndexOfScalar(u8, name, '@') orelse return false;
        const host = name[at + 1 ..];
        if (subtree.len > 0 and subtree[0] == '.')
            return dnsNameInSubtree(host, subtree);
        return asciiEqlIgnoreCaseTrim(host, subtree);
    }

    fn uriNameInSubtree(uri: []const u8, subtree: []const u8) bool {
        const scheme = mem.indexOf(u8, uri, "://") orelse return false;
        var authority = uri[scheme + 3 ..];
        if (mem.indexOfAny(u8, authority, "/?#")) |end| authority = authority[0..end];
        if (mem.indexOfScalar(u8, authority, '@')) |at| authority = authority[at + 1 ..];
        if (mem.indexOfScalar(u8, authority, ':')) |port| authority = authority[0..port];
        // RFC 5280 §4.2.1.10: a bare host (no leading '.') is an exact host
        // match; a leading '.' matches any subdomain.
        if (subtree.len > 0 and subtree[0] == '.')
            return dnsNameInSubtree(authority, subtree);
        return asciiEqlIgnoreCaseTrim(authority, subtree);
    }

    fn baseDistanceIsZero(distance: []const u8) bool {
        if (distance.len == 0) return false;
        for (distance) |byte| {
            if (byte != 0) return false;
        }
        return true;
    }

    fn ipAddressInSubtree(address: []const u8, subtree: []const u8) NameConstraintError!bool {
        const mask_start: usize = switch (subtree.len) {
            8 => 4,
            32 => 16,
            else => return error.CertificateFieldHasInvalidLength,
        };
        const ipv4_mapped_prefix = [12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };
        // RFC 4291 §2.2.3 — an IPv4-mapped IPv6 SAN is the IPv4 address
        // for a constraint expressed in IPv4 form, and an IPv4 SAN also
        // matches a constraint expressed in IPv4-mapped IPv6 form.
        if (mask_start == 4) {
            const effective: []const u8 = switch (address.len) {
                4 => address,
                16 => if (mem.eql(u8, address[0..12], &ipv4_mapped_prefix))
                    address[12..]
                else
                    return false,
                else => return false,
            };
            for (effective, subtree[0..4], subtree[4..]) |addr, base, mask| {
                if ((addr & mask) != (base & mask)) return false;
            }
            return true;
        }
        var mapped: [16]u8 = undefined;
        const effective: []const u8 = switch (address.len) {
            16 => address,
            4 => blk: {
                // An IPv4 SAN matches an IPv6 subtree only when that subtree
                // is inside the IPv4-mapped prefix ::ffff:0:0/96.
                if (!mem.eql(u8, subtree[0..12], &ipv4_mapped_prefix)) return false;
                for (subtree[16..28]) |mask| if (mask != 0xff) return false;
                @memcpy(mapped[0..12], &ipv4_mapped_prefix);
                @memcpy(mapped[12..], address);
                break :blk mapped[0..];
            },
            else => return false,
        };
        for (effective, subtree[0..16], subtree[16..]) |addr, base, mask| {
            if ((addr & mask) != (base & mask)) return false;
        }
        return true;
    }

    fn trimTrailingDot(value: []const u8) []const u8 {
        if (value.len > 1 and value[value.len - 1] == '.') return value[0 .. value.len - 1];
        return value;
    }

    fn asciiEndsWithIgnoreCase(value: []const u8, suffix: []const u8) bool {
        if (value.len < suffix.len) return false;
        return std.ascii.eqlIgnoreCase(value[value.len - suffix.len ..], suffix);
    }

    /// Case-insensitive equality after trimming trailing dots from both sides.
    /// Used for RFC 5280 §4.2.1.10 bare-host rfc822Name/URI exact-match checks.
    fn asciiEqlIgnoreCaseTrim(a: []const u8, b: []const u8) bool {
        return std.ascii.eqlIgnoreCase(trimTrailingDot(a), trimTrailingDot(b));
    }

    /// RFC 5280 §4.2.1.3 — KeyUsage is a BIT STRING. Missing extension means
    /// no key-usage restriction; present extension must contain the requested bit.
    pub fn allowsKeyUsage(p: Parsed, bit_index: u4) ParseError!bool {
        const extension = p.keyUsage();
        if (extension.len == 0) return true;

        const bit_string_elem = try der.Element.parse(extension, 0);
        if (bit_string_elem.identifier.tag != .bitstring) return error.CertificateFieldHasWrongDataType;
        if (bit_string_elem.slice.start == bit_string_elem.slice.end) return error.CertificateHasInvalidBitString;

        const unused_bits = extension[bit_string_elem.slice.start];
        if (unused_bits > 7) return error.CertificateHasInvalidBitString;
        const bits: der.Element.Slice = .{
            .start = bit_string_elem.slice.start + 1,
            .end = bit_string_elem.slice.end,
        };
        const data_len = bits.end - bits.start;
        if (data_len == 0) {
            if (unused_bits != 0) return error.CertificateHasInvalidBitString;
            return false;
        }
        const bit_len = data_len * 8 - unused_bits;
        if (bit_index >= bit_len) return false;

        const byte_index: usize = bit_index / 8;
        const mask: u8 = @as(u8, 0x80) >> @intCast(bit_index % 8);
        return (extension[bits.start + byte_index] & mask) != 0;
    }

    /// RFC 5280 §4.2.1.12 — ExtendedKeyUsage is a sequence of OIDs. Missing
    /// extension means no EKU restriction; present extension must include OID.
    pub fn allowsExtKeyUsage(p: Parsed, oid: []const u8) ParseError!bool {
        const extension = p.extKeyUsage();
        if (extension.len == 0) return true;

        const sequence = try der.Element.parse(extension, 0);
        if (sequence.identifier.class != .universal or sequence.identifier.tag != .sequence)
            return error.CertificateFieldHasWrongDataType;
        if (sequence.slice.end != extension.len) return error.CertificateFieldHasInvalidLength;
        var oid_i = sequence.slice.start;
        while (oid_i < sequence.slice.end) {
            const oid_elem = try der.Element.parse(extension, oid_i);
            oid_i = oid_elem.slice.end;
            if (oid_elem.identifier.tag != .object_identifier) return error.CertificateFieldHasWrongDataType;
            if (mem.eql(u8, extension[oid_elem.slice.start..oid_elem.slice.end], oid)) return true;
        }
        return false;
    }

    pub const VerifyError = error{
        CertificateIssuerMismatch,
        CertificateNotYetValid,
        CertificateExpired,
        CertificateSignatureAlgorithmUnsupported,
        CertificateSignatureAlgorithmMismatch,
        CertificateFieldHasInvalidLength,
        CertificateFieldHasWrongDataType,
        CertificatePublicKeyInvalid,
        CertificateSignatureInvalidLength,
        CertificateSignatureInvalid,
        CertificateSignatureUnsupportedBitCount,
        CertificateSignatureNamedCurveUnsupported,
        /// The selected crypto backend failed inside a provider call. This is
        /// not a verdict on the certificate; the handshake reports it as
        /// `internal_error` (RFC 8446 §6.2).
        LibcryptoFailed,
    };

    /// This function verifies:
    ///  * That the subject's issuer is indeed the provided issuer.
    ///  * The time validity of the subject.
    ///  * The signature.
    pub fn verify(parsed_subject: Parsed, parsed_issuer: Parsed, now_sec: i64) VerifyError!void {
        // Check that the subject's issuer name matches the issuer's
        // subject name.
        if (!mem.eql(u8, parsed_subject.issuer(), parsed_issuer.subject())) {
            return error.CertificateIssuerMismatch;
        }

        if (now_sec < parsed_subject.validity.not_before)
            return error.CertificateNotYetValid;
        if (now_sec > parsed_subject.validity.not_after)
            return error.CertificateExpired;

        switch (parsed_subject.signature_algorithm) {
            inline .sha1WithRSAEncryption,
            .sha224WithRSAEncryption,
            .sha256WithRSAEncryption,
            .sha384WithRSAEncryption,
            .sha512WithRSAEncryption,
            => |algorithm| return verifyRsa(
                algorithm.Hash(),
                parsed_subject.message(),
                parsed_subject.signature(),
                parsed_issuer.pub_key_algo,
                parsed_issuer.pubKey(),
            ),

            inline .ecdsa_with_SHA224,
            .ecdsa_with_SHA256,
            .ecdsa_with_SHA384,
            .ecdsa_with_SHA512,
            => |algorithm| return verify_ecdsa(
                algorithm.Hash(),
                parsed_subject.message(),
                parsed_subject.signature(),
                parsed_issuer.pub_key_algo,
                parsed_issuer.pubKey(),
            ),

            .md2WithRSAEncryption, .md5WithRSAEncryption => {
                return error.CertificateSignatureAlgorithmUnsupported;
            },

            .curveEd25519 => return verifyEd25519(
                parsed_subject.message(),
                parsed_subject.signature(),
                parsed_issuer.pub_key_algo,
                parsed_issuer.pubKey(),
            ),

            inline .rsassaPss_with_SHA256,
            .rsassaPss_with_SHA384,
            .rsassaPss_with_SHA512,
            => |algorithm| return verifyRsaPss(
                algorithm.Hash(),
                parsed_subject.message(),
                parsed_subject.signature(),
                parsed_issuer.pub_key_algo,
                parsed_issuer.pubKey(),
            ),

            // RFC 9881 §2, draft-ietf-tls-mldsa-06 §3 — pure ML-DSA over the
            // TBSCertificate, empty FIPS 204 context, signature scheme and
            // issuer key parameter set must agree.
            .ml_dsa_44 => return verifyMlDsa(
                .mldsa44,
                parsed_subject.message(),
                parsed_subject.signature(),
                parsed_issuer.pub_key_algo,
                parsed_issuer.pubKey(),
            ),
            .ml_dsa_65 => return verifyMlDsa(
                .mldsa65,
                parsed_subject.message(),
                parsed_subject.signature(),
                parsed_issuer.pub_key_algo,
                parsed_issuer.pubKey(),
            ),
            .ml_dsa_87 => return verifyMlDsa(
                .mldsa87,
                parsed_subject.message(),
                parsed_subject.signature(),
                parsed_issuer.pub_key_algo,
                parsed_issuer.pubKey(),
            ),
        }
    }

    pub const VerifyHostNameError = error{
        CertificateHostMismatch,
        CertificateFieldHasInvalidLength,
        CertificateFieldHasWrongDataType,
    };

    /// The verifier compares an ASCII reference identity against the subject
    /// alternate names: a DNS name against DNS-ID entries, and an address
    /// literal against iPAddress entries. Internationalized labels use
    /// caller-produced A-labels. Non-ASCII reference names return
    /// CertificateHostMismatch. Non-ASCII DNS-ID entries do not match.
    ///
    /// Callers own IDNA conversion and syntax checks for reference names.
    /// This function does not validate Punycode.
    ///
    /// RFC 6125 §6.4.4, RFC 9525 §6.1, RFC 9525 §6.2.1.
    pub fn verifyHostName(parsed_subject: Parsed, host_name: []const u8) VerifyHostNameError!void {
        for (host_name) |byte| if (!std.ascii.isAscii(byte)) return error.CertificateHostMismatch;
        // RFC 6125 §6.4.4 and RFC 9525 §6.1 deprecate Common Name matching;
        // DNS-ID subjectAltName is authoritative.
        const subject_alt_name = parsed_subject.subjectAltName();
        if (subject_alt_name.len == 0) return error.CertificateHostMismatch;

        const general_names = try der.Element.parse(subject_alt_name, 0);
        if (general_names.identifier.class != .universal or
            general_names.identifier.tag != .sequence or
            general_names.identifier.pc != .constructed)
            return error.CertificateFieldHasWrongDataType;
        // RFC 9525 §6.2.1 — the form of the reference identity decides which
        // GeneralName type can match it. A DNS name matches dNSName only; an
        // address literal matches iPAddress only. Neither crosses over.
        const reference: ReferenceIdentity = .fromText(host_name);
        var name_i = general_names.slice.start;
        while (name_i < general_names.slice.end) {
            const general_name = try der.Element.parse(subject_alt_name, name_i);
            name_i = general_name.slice.end;
            if (general_name.identifier.class != .context_specific) continue;
            const value = subject_alt_name[general_name.slice.start..general_name.slice.end];
            switch (@as(
                GeneralNameTag,
                @fromBackingInt(@backingInt(general_name.identifier.tag)),
            )) {
                .dNSName => switch (reference) {
                    .dns => |dns_name| if (checkHostName(dns_name, value)) return,
                    .ip4, .ip6 => {},
                },
                .iPAddress => if (reference.matchesIpAddress(value)) return,
                else => {},
            }
        }

        return error.CertificateHostMismatch;
    }

    /// The reference identity a caller verifies against, in the form that
    /// decides which subjectAltName entries can match it.
    ///
    /// RFC 9525 §6.2.1.
    const ReferenceIdentity = union(enum) {
        dns: []const u8,
        ip4: [4]u8,
        ip6: [16]u8,

        /// Text that parses as neither literal is a DNS name, which is the
        /// only reason this cannot fail. IPv4 and IPv6 references stay in
        /// their own textual family; an IPv4-mapped IPv6 literal is an IPv6
        /// reference and does not match a four-octet SAN.
        fn fromText(host_name: []const u8) ReferenceIdentity {
            if (stdx.net.Ip4.parse(host_name)) |ip4| {
                return .{ .ip4 = ip4.bytes };
            } else |_| {}
            if (stdx.net.Ip6Address.parse(host_name, 0)) |ip6| {
                return .{ .ip6 = ip6.bytes };
            } else |_| {}
            return .{ .dns = host_name };
        }

        /// An iPAddress entry is the address in network byte order: four
        /// octets for IPv4 and sixteen for IPv6. Matching never crosses the
        /// two forms, and a DNS reference has no iPAddress form.
        fn matchesIpAddress(self: ReferenceIdentity, san: []const u8) bool {
            return switch (self) {
                .dns => false,
                .ip4 => |octets| san.len == 4 and mem.eql(u8, san, &octets),
                .ip6 => |octets| san.len == 16 and mem.eql(u8, san, &octets),
            };
        }
    };

    /// Whether `host` is an IPv4 or IPv6 literal rather than a DNS name.
    /// An address verifies against iPAddress SANs and must not be sent as a
    /// HostName in SNI (RFC 6066 §3).
    pub fn isAddressLiteral(host: []const u8) bool {
        return switch (ReferenceIdentity.fromText(host)) {
            .ip4, .ip6 => true,
            .dns => false,
        };
    }

    // RFC 9525 §6.3 — ASCII comparison follows caller-owned IDNA conversion.
    // A wildcard occupies the complete leftmost label.
    fn checkHostName(host_name: []const u8, dns_name: []const u8) bool {
        // Empty strings should not match
        if (host_name.len == 0 or dns_name.len == 0) return false;

        // RFC 6125 Section 6.4.1: Exact match (case-insensitive)
        if (std.ascii.eqlIgnoreCase(dns_name, host_name)) {
            return true; // exact match
        }

        // RFC 6125 Section 6.4.3: Wildcard certificates
        // Wildcard must be leftmost label and in the form "*.rest.of.domain"
        if (dns_name.len >= 3 and mem.startsWith(u8, dns_name, "*.")) {
            const wildcard_suffix = dns_name[2..];

            // This rejects top-level wildcards without embedding a full PSL.
            if (mem.indexOfScalar(u8, wildcard_suffix, '.') == null) return false;

            // No additional wildcards allowed in the suffix
            if (mem.indexOf(u8, wildcard_suffix, "*") != null) return false;

            // Find the first dot in hostname to split first label from rest
            const dot_pos = mem.indexOf(u8, host_name, ".") orelse return false;

            // Wildcard matches exactly one label, so compare the rest
            const host_suffix = host_name[dot_pos + 1 ..];

            // Match suffixes (case-insensitive per RFC 6125)
            return std.ascii.eqlIgnoreCase(wildcard_suffix, host_suffix);
        }

        return false;
    }
};

// RFC 5280 §4.2.1.6 — dNSName is the context-specific [2] GeneralName,
// not a universal tag with the same tag number.
test "Parsed.verifyHostName rejects universal tag 2 as dNSName" {
    const san = "\x30\x0c\x02\x0avictim.com";
    const parsed = parsedForNameConstraintsTest(
        san,
        .empty,
        .{ .start = 0, .end = san.len },
        .empty,
        false,
    );

    try testing.expectError(error.CertificateHostMismatch, parsed.verifyHostName("victim.com"));
}

// RFC 6125 §6.4.4 and RFC 9525 §6.1 — DNS-ID SANs, not the deprecated
// Common Name, identify the host.
test "Parsed.verifyHostName requires dNSName SAN" {
    const common_name = "example.com";
    const without_san = parsedForNameConstraintsTest(
        common_name,
        .empty,
        .empty,
        .{ .start = 0, .end = common_name.len },
        false,
    );
    try testing.expectError(
        error.CertificateHostMismatch,
        without_san.verifyHostName("example.com"),
    );

    const san = "\x30\x0d\x82\x0bexample.com";
    const with_san = parsedForNameConstraintsTest(
        san,
        .empty,
        .{ .start = 0, .end = san.len },
        .empty,
        false,
    );
    try with_san.verifyHostName("example.com");
}

// RFC 9525 §6.3 — callers supply A-labels, compared as case-insensitive ASCII.
test "Parsed.verifyHostName accepts caller-converted A-labels" {
    const san = "\x30\x17\x82\x15xn--bcher-kva.example";
    const parsed = parsedForNameConstraintsTest(
        san,
        .empty,
        .{ .start = 0, .end = san.len },
        .empty,
        false,
    );
    try parsed.verifyHostName("xn--bcher-kva.example");
    try parsed.verifyHostName("XN--BCHER-KVA.EXAMPLE");
    try testing.expectError(
        error.CertificateHostMismatch,
        parsed.verifyHostName("bücher.example"),
    );
}

// RFC 9525 §6.3 — a wildcard matches an A-label, not an unconverted U-label.
test "Parsed.verifyHostName rejects U-label references under a wildcard" {
    const san = "\x30\x0f\x82\x0d*.example.com";
    const parsed = parsedForNameConstraintsTest(
        san,
        .empty,
        .{ .start = 0, .end = san.len },
        .empty,
        false,
    );
    try parsed.verifyHostName("xn--bcher-kva.example.com");
    try testing.expectError(
        error.CertificateHostMismatch,
        parsed.verifyHostName("bücher.example.com"),
    );
}

// RFC 9525 §2 and §6.3 — matching never treats raw UTF-8 as a DNS-ID.
test "Parsed.verifyHostName rejects matching non-ASCII DNS identities" {
    const san = "\x30\x11\x82\x0fbücher.example";
    const parsed = parsedForNameConstraintsTest(
        san,
        .empty,
        .{ .start = 0, .end = san.len },
        .empty,
        false,
    );
    try testing.expectError(
        error.CertificateHostMismatch,
        parsed.verifyHostName("bücher.example"),
    );
    try testing.expectError(
        error.CertificateHostMismatch,
        parsed.verifyHostName("xn--bcher-kva.example"),
    );
}

// RFC 9525 §6.2.1 — a reference identity that is an IPv4 address is compared
// against iPAddress entries, in the four-octet form.
test "Parsed.verifyHostName matches an IPv4 reference against a four-octet SAN" {
    const san = "\x30\x06\x87\x04\x7F\x00\x00\x01";
    const parsed = parsedForNameConstraintsTest(
        san,
        .empty,
        .{ .start = 0, .end = san.len },
        .empty,
        false,
    );
    try parsed.verifyHostName("127.0.0.1");
    try testing.expectError(error.CertificateHostMismatch, parsed.verifyHostName("127.0.0.2"));
    // A dotted quad with leading zeros is not canonical text, so it is not the
    // same reference identity.
    try testing.expectError(
        error.CertificateHostMismatch,
        parsed.verifyHostName("127.000.000.001"),
    );
}

// RFC 9525 §6.2.1 — an IPv6 reference identity is compared against the
// sixteen-octet form.
test "Parsed.verifyHostName matches an IPv6 reference against a sixteen-octet SAN" {
    const san = "\x30\x12\x87\x10\x20\x01\x0d\xb8\x00\x00\x00\x00" ++
        "\x00\x00\x00\x00\x00\x00\x00\x01";
    const parsed = parsedForNameConstraintsTest(
        san,
        .empty,
        .{ .start = 0, .end = san.len },
        .empty,
        false,
    );
    try parsed.verifyHostName("2001:db8::1");
    try parsed.verifyHostName("2001:0db8:0000:0000:0000:0000:0000:0001");
    try testing.expectError(error.CertificateHostMismatch, parsed.verifyHostName("2001:db8::2"));
}

// RFC 9525 §6.2.1 — an iPAddress SAN matches only a reference in the same
// address family: a sixteen-octet mapped SAN does not match a dotted-quad
// reference, and a four-octet SAN does not match a mapped literal.
test "Parsed.verifyHostName keeps IPv4-mapped IPv6 addresses in their own family" {
    const mapped = "\x30\x12\x87\x10\x00\x00\x00\x00\x00\x00\x00\x00" ++
        "\x00\x00\xff\xff\x7F\x00\x00\x01";
    const parsed_mapped = parsedForNameConstraintsTest(
        mapped,
        .empty,
        .{ .start = 0, .end = mapped.len },
        .empty,
        false,
    );
    try testing.expectError(
        error.CertificateHostMismatch,
        parsed_mapped.verifyHostName("127.0.0.1"),
    );
    try parsed_mapped.verifyHostName("::ffff:127.0.0.1");

    const four_octet = "\x30\x06\x87\x04\x7F\x00\x00\x01";
    const parsed_four = parsedForNameConstraintsTest(
        four_octet,
        .empty,
        .{ .start = 0, .end = four_octet.len },
        .empty,
        false,
    );
    try parsed_four.verifyHostName("127.0.0.1");
    try testing.expectError(
        error.CertificateHostMismatch,
        parsed_four.verifyHostName("::ffff:127.0.0.1"),
    );
}

// RFC 9525 §6.2.1 — the two forms never cross-match: an address is not a
// dNSName, and a DNS name is not an iPAddress.
test "Parsed.verifyHostName never crosses address and DNS forms" {
    const dns_san = "\x30\x0d\x82\x0bexample.com";
    const parsed_dns = parsedForNameConstraintsTest(
        dns_san,
        .empty,
        .{ .start = 0, .end = dns_san.len },
        .empty,
        false,
    );
    try testing.expectError(error.CertificateHostMismatch, parsed_dns.verifyHostName("127.0.0.1"));

    const ip_san = "\x30\x06\x87\x04\x7F\x00\x00\x01";
    const parsed_ip = parsedForNameConstraintsTest(
        ip_san,
        .empty,
        .{ .start = 0, .end = ip_san.len },
        .empty,
        false,
    );
    try testing.expectError(error.CertificateHostMismatch, parsed_ip.verifyHostName("example.com"));
}

// RFC 6125 §6.4.3 — a wildcard is a DNS-ID pattern and matches no address,
// however the address is spelled.
test "Parsed.verifyHostName: a wildcard dNSName does not match an address" {
    const san = "\x30\x09\x82\x07*.0.0.1";
    const parsed = parsedForNameConstraintsTest(
        san,
        .empty,
        .{ .start = 0, .end = san.len },
        .empty,
        false,
    );
    try testing.expectError(error.CertificateHostMismatch, parsed.verifyHostName("127.0.0.1"));
}

// RFC 9525 §6.2.1 — a certificate carrying both forms accepts the matching
// entry and still rejects a reference that matches neither.
test "Parsed.verifyHostName: both SAN forms, one match" {
    const san = "\x30\x13\x82\x0bexample.com\x87\x04\x7F\x00\x00\x01";
    const parsed = parsedForNameConstraintsTest(
        san,
        .empty,
        .{ .start = 0, .end = san.len },
        .empty,
        false,
    );
    try parsed.verifyHostName("example.com");
    try parsed.verifyHostName("127.0.0.1");
    try testing.expectError(error.CertificateHostMismatch, parsed.verifyHostName("example.org"));
    try testing.expectError(error.CertificateHostMismatch, parsed.verifyHostName("127.0.0.2"));
}

// ───────────────────────────────
// Identity inspection (#172)
// ───────────────────────────────

/// Minimal DER writer for the inspection tests: short-form lengths only, which
/// is all a test builder needs.
const TestDer = struct {
    out: []u8,
    len: usize = 0,

    fn open(self: *TestDer, tag: u8) usize {
        self.out[self.len] = tag;
        self.out[self.len + 1] = 0;
        self.len += 2;
        return self.len - 1;
    }

    fn close(self: *TestDer, length_byte: usize) void {
        self.out[length_byte] = @intCast(self.len - length_byte - 1);
    }

    fn raw(self: *TestDer, bytes: []const u8) void {
        @memcpy(self.out[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }

    fn slice(self: *const TestDer) []const u8 {
        return self.out[0..self.len];
    }
};

/// RDN sequence content (what `NameIterator.init` walks) holding one
/// AttributeTypeAndValue whose value uses `value_tag`.
fn oneAttribute(builder: *TestDer, oid: []const u8, value_tag: u8, value: []const u8) void {
    const rdn = builder.open(0x31);
    const atav = builder.open(0x30);
    const oid_head = [2]u8{ 0x06, @intCast(oid.len) };
    builder.raw(&oid_head);
    builder.raw(oid);
    const val = builder.open(value_tag);
    builder.raw(value);
    builder.close(val);
    builder.close(atav);
    builder.close(rdn);
}

const oid_common_name = &[_]u8{ 0x55, 0x04, 0x03 };
const oid_organization = &[_]u8{ 0x55, 0x04, 0x0a };

fn parsedWithSubject(buffer: []const u8, subject: Parsed.Slice) Parsed {
    var parsed = parsedForNameConstraintsTest(buffer, .empty, .empty, .empty, false);
    parsed.subject_slice = subject;
    parsed.issuer_slice = subject;
    return parsed;
}

fn renderString(value: DirectoryString, out: []u8) ![]const u8 {
    var w: Io.Writer = .fixed(out);
    try value.write(&w);
    return w.buffered();
}

// RFC 5280 §4.1.2.4, §4.2.1.6 — a verified certificate's subject and SANs are
// reachable as values, without the caller decoding DER (#172).
test "inspect: a real certificate yields its subject and SANs" {
    const fixture = @import("fixtures");
    const parsed = try Certificate.parse(.{
        .buffer = &fixture.chain_leaf_der,
        .index = 0,
    });

    var subject = parsed.subjectAttributes();
    var names: usize = 0;
    var rendered: [128]u8 = undefined;
    while (try subject.next()) |entry| {
        switch (entry.attribute orelse continue) {
            .commonName => {
                names += 1;
                try testing.expectEqualStrings(
                    "chain.test",
                    try renderString(entry.value, &rendered),
                );
            },
            else => {},
        }
    }
    try testing.expectEqual(@as(usize, 1), names);

    var issuer = parsed.issuerAttributes();
    var issuer_names: usize = 0;
    while (try issuer.next()) |entry| {
        switch (entry.attribute orelse continue) {
            .commonName => {
                issuer_names += 1;
                try testing.expectEqualStrings(
                    "ztls test intermediate",
                    try renderString(entry.value, &rendered),
                );
            },
            else => {},
        }
    }
    try testing.expectEqual(@as(usize, 1), issuer_names);

    var sans = try parsed.subjectAltNames();
    var dns_names: usize = 0;
    while (try sans.next()) |name| {
        try testing.expectEqual(GeneralNameTag.dNSName, name.kind);
        dns_names += 1;
        if (dns_names == 1) try testing.expectEqualStrings("chain.test", name.value);
        if (dns_names == 2) try testing.expectEqualStrings("www.chain.test", name.value);
    }
    try testing.expectEqual(@as(usize, 2), dns_names);
}

// RFC 5280 §4.1.2.4 — every DirectoryString form a chain can carry is either
// rendered as text or shown as escapes, and nothing is guessed at.
test "inspect: DirectoryString encodings render or escape" {
    const cases = [_]struct {
        tag: u8,
        value: []const u8,
        expected: []const u8,
    }{
        // utf8String, printableString, ia5String: ASCII text as-is.
        .{ .tag = 12, .value = "example.com", .expected = "example.com" },
        .{ .tag = 19, .value = "Example Ltd", .expected = "Example Ltd" },
        .{ .tag = 22, .value = "admin@example.com", .expected = "admin@example.com" },
        // BMPString: UCS-2 big-endian, so "Aé" is 0041 00e9, é as C3 A9.
        .{ .tag = 30, .value = "\x00\x41\x00\xe9", .expected = "A\xc3\xa9" },
        // A surrogate pair for U+1F600, four bytes of UTF-8.
        .{
            .tag = 30,
            .value = "\xd8\x3d\xde\x00",
            .expected = "\xf0\x9f\x98\x80",
        },
        // UniversalString: UTF-32 big-endian, U+00e9.
        .{ .tag = 28, .value = "\x00\x00\x00\xe9", .expected = "\xc3\xa9" },
        // TeletexString is T.61 with national variants. Not guessed at: every
        // byte is shown.
        .{ .tag = 20, .value = "Joe", .expected = "\\x4a\\x6f\\x65" },
    };
    for (cases) |case| {
        var buf: [64]u8 = undefined;
        var builder: TestDer = .{ .out = &buf };
        oneAttribute(&builder, oid_common_name, case.tag, case.value);
        var it: NameIterator = .init(builder.slice());
        const entry = (try it.next()).?;
        try testing.expectEqual(Attribute.commonName, entry.attribute.?);

        var out: [64]u8 = undefined;
        try testing.expectEqualStrings(case.expected, try renderString(entry.value, &out));
        try testing.expectEqual(@as(?NameEntry, null), try it.next());
    }
}

// The value comes from the peer. A name holding a newline, an ESC, or invalid
// UTF-8 must not reach a terminal or a log line as itself.
test "inspect: hostile bytes are escaped, not printed" {
    var buf: [128]u8 = undefined;
    var builder: TestDer = .{ .out = &buf };
    // A newline, an ESC, and a lone continuation byte, all in one value.
    oneAttribute(&builder, oid_common_name, 12, "ok\nFAKE: \x1b\x80x");

    var it: NameIterator = .init(builder.slice());
    const entry = (try it.next()).?;
    var out: [128]u8 = undefined;
    try testing.expectEqualStrings(
        "ok\\x0aFAKE: \\x1b\\x80x",
        try renderString(entry.value, &out),
    );
}

// RFC 5280 §4.2.1.6 — every GeneralName kind is reported with the bytes the
// certificate carried, and the container is unwrapped for the caller.
test "inspect: SAN kinds and values" {
    var buf: [256]u8 = undefined;
    var builder: TestDer = .{ .out = &buf };
    const list = builder.open(0x30);
    builder.raw("\x82\x0bexample.com"); // [2] dNSName
    builder.raw("\x87\x04\x7f\x00\x00\x01"); // [7] iPAddress, 4 octets
    builder.raw("\x81\x11admin@example.com"); // [1] rfc822Name
    builder.raw("\x86\x13https://example.com"); // [6] URI
    builder.close(list);

    var parsed = parsedForNameConstraintsTest(
        &buf,
        .empty,
        .{ .start = 0, .end = @intCast(builder.len) },
        .empty,
        false,
    );
    var sans = try parsed.subjectAltNames();

    const first = (try sans.next()).?;
    try testing.expectEqual(GeneralNameTag.dNSName, first.kind);
    try testing.expectEqualStrings("example.com", first.value);

    const second = (try sans.next()).?;
    try testing.expectEqual(GeneralNameTag.iPAddress, second.kind);
    try testing.expectEqualSlices(u8, &.{ 0x7f, 0x00, 0x00, 0x01 }, second.value);

    const third = (try sans.next()).?;
    try testing.expectEqual(GeneralNameTag.rfc822Name, third.kind);
    try testing.expectEqualStrings("admin@example.com", third.value);

    const fourth = (try sans.next()).?;
    try testing.expectEqual(GeneralNameTag.uniformResourceIdentifier, fourth.kind);
    try testing.expectEqualStrings("https://example.com", fourth.value);

    try testing.expectEqual(@as(?GeneralName, null), try sans.next());

    // No extension at all is an empty walk, not an error.
    const absent = parsedForNameConstraintsTest(&buf, .empty, .empty, .empty, false);
    var empty = try absent.subjectAltNames();
    try testing.expectEqual(@as(?GeneralName, null), try empty.next());
}

// An attribute this parser does not model is still reportable: the raw OID
// travels with a null name, so a display can show it rather than drop the
// attribute.
test "inspect: an unknown attribute keeps its OID" {
    var buf: [64]u8 = undefined;
    var builder: TestDer = .{ .out = &buf };
    const unknown_oid = &[_]u8{ 0x2a, 0x03, 0x04 };
    oneAttribute(&builder, unknown_oid, 12, "x");

    var it: NameIterator = .init(builder.slice());
    const entry = (try it.next()).?;
    try testing.expectEqual(@as(?Attribute, null), entry.attribute);
    try testing.expectEqualSlices(u8, unknown_oid, entry.oid);
}

// RFC 6125 §6.4.3 and CA/B Forum BR §3.2.2.6 — wildcard certificates must
// not match directly below a public suffix.
test "Parsed.checkHostName rejects public suffix wildcard" {
    try testing.expect(!Parsed.checkHostName("foo.com", "*.com"));
    try testing.expect(Parsed.checkHostName("host.example.com", "*.example.com"));
}

test "Parsed.checkHostName RFC 6125 compliance" {
    const expectEqual = testing.expectEqual;

    // Exact match tests
    try expectEqual(true, Parsed.checkHostName("ziglang.org", "ziglang.org"));
    try expectEqual(true, Parsed.checkHostName("ziglang.org", "Ziglang.org")); // case insensitive
    try expectEqual(true, Parsed.checkHostName("ZIGLANG.ORG", "ziglang.org")); // case insensitive

    // Valid wildcard matches
    try expectEqual(true, Parsed.checkHostName("bar.ziglang.org", "*.ziglang.org"));
    try expectEqual(true, Parsed.checkHostName("BAR.ziglang.org", "*.Ziglang.ORG")); // case insensitive

    // RFC 6125: Wildcard matches exactly one label
    try expectEqual(false, Parsed.checkHostName("foo.bar.ziglang.org", "*.ziglang.org"));
    try expectEqual(false, Parsed.checkHostName("ziglang.org", "*.ziglang.org")); // no empty match

    // RFC 6125: No partial wildcards allowed
    try expectEqual(false, Parsed.checkHostName("ziglang.org", "zig*.org"));
    try expectEqual(false, Parsed.checkHostName("ziglang.org", "*lang.org"));
    try expectEqual(false, Parsed.checkHostName("ziglang.org", "zi*ng.org"));

    // RFC 6125: No multiple wildcards
    try expectEqual(false, Parsed.checkHostName("foo.bar.org", "*.*.org"));

    // RFC 6125: Wildcard must be in leftmost label
    try expectEqual(false, Parsed.checkHostName("foo.bar.org", "foo.*.org"));

    // Single label hostnames should not match wildcards
    try expectEqual(false, Parsed.checkHostName("localhost", "*.local"));
    try expectEqual(false, Parsed.checkHostName("localhost", "*.localhost"));

    // Edge cases
    try expectEqual(false, Parsed.checkHostName("", ""));
    try expectEqual(false, Parsed.checkHostName("example.com", ""));
    try expectEqual(false, Parsed.checkHostName("", "*.example.com"));
    try expectEqual(false, Parsed.checkHostName("example.com", "*"));
    try expectEqual(false, Parsed.checkHostName("example.com", "*."));
}

// RFC 5280 §4.2.1.3 — KeyUsage.digitalSignature is bit 0 in the BIT STRING.
test "Parsed.allowsKeyUsage reads digitalSignature" {
    const parsed: Parsed = .{
        .certificate = .{ .buffer = "\x03\x02\x07\x80", .index = 0 },
        .issuer_slice = .empty,
        .subject_slice = .empty,
        .common_name_slice = .empty,
        .signature_slice = .empty,
        .signature_algorithm = .ecdsa_with_SHA256,
        .pub_key_algo = .{ .curveEd25519 = {} },
        .pub_key_slice = .empty,
        .message_slice = .empty,
        .subject_alt_name_slice = .empty,
        .key_usage_slice = .{ .start = 0, .end = 4 },
        .ext_key_usage_slice = .empty,
        .name_constraints_slice = .empty,
        .name_constraints_critical = false,
        .is_ca = false,
        .basic_constraints_path_len = null,
        .validity = .{ .not_before = 0, .not_after = 0 },
        .version = .v3,
    };

    try testing.expect(try parsed.allowsKeyUsage(0));
    try testing.expect(!try parsed.allowsKeyUsage(1));
}

// RFC 5280 §4.2.1.3 — a BIT STRING with only the unused-bits octet and a
// non-zero unused-bits count is malformed and must not underflow bit length.
test "Parsed.allowsKeyUsage rejects malformed empty bit payload" {
    const parsed: Parsed = .{
        .certificate = .{ .buffer = "\x03\x01\x05", .index = 0 },
        .issuer_slice = .empty,
        .subject_slice = .empty,
        .common_name_slice = .empty,
        .signature_slice = .empty,
        .signature_algorithm = .ecdsa_with_SHA256,
        .pub_key_algo = .{ .curveEd25519 = {} },
        .pub_key_slice = .empty,
        .message_slice = .empty,
        .subject_alt_name_slice = .empty,
        .key_usage_slice = .{ .start = 0, .end = 3 },
        .ext_key_usage_slice = .empty,
        .name_constraints_slice = .empty,
        .name_constraints_critical = false,
        .is_ca = false,
        .basic_constraints_path_len = null,
        .validity = .{ .not_before = 0, .not_after = 0 },
        .version = .v3,
    };

    try testing.expectError(error.CertificateHasInvalidBitString, parsed.allowsKeyUsage(0));
}

// RFC 5280 §4.2.1.12 — ExtendedKeyUsage contains id-kp-serverAuth as an OID.
test "Parsed.allowsExtKeyUsage finds serverAuth" {
    const server_auth_oid = [_]u8{ 0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01 };
    const parsed: Parsed = .{
        .certificate = .{
            .buffer = "\x30\x0a\x06\x08\x2b\x06\x01\x05\x05\x07\x03\x01",
            .index = 0,
        },
        .issuer_slice = .empty,
        .subject_slice = .empty,
        .common_name_slice = .empty,
        .signature_slice = .empty,
        .signature_algorithm = .ecdsa_with_SHA256,
        .pub_key_algo = .{ .curveEd25519 = {} },
        .pub_key_slice = .empty,
        .message_slice = .empty,
        .subject_alt_name_slice = .empty,
        .key_usage_slice = .empty,
        .ext_key_usage_slice = .{ .start = 0, .end = 12 },
        .name_constraints_slice = .empty,
        .name_constraints_critical = false,
        .is_ca = false,
        .basic_constraints_path_len = null,
        .validity = .{ .not_before = 0, .not_after = 0 },
        .version = .v3,
    };

    try testing.expect(try parsed.allowsExtKeyUsage(&server_auth_oid));
    try testing.expect(!try parsed.allowsExtKeyUsage(&.{
        0x2b,
        0x06,
        0x01,
        0x05,
        0x05,
        0x07,
        0x03,
        0x02,
    }));
}

// RFC 5280 §4.2.1.12 — ExtKeyUsageSyntax is a SEQUENCE OF KeyPurposeId.
test "Parsed.allowsExtKeyUsage rejects non-SEQUENCE wrapper" {
    const malformed_eku = "\x04\x0a\x06\x08\x2b\x06\x01\x05\x05\x07\x03\x01";
    const parsed: Parsed = .{
        .certificate = .{ .buffer = malformed_eku, .index = 0 },
        .issuer_slice = .empty,
        .subject_slice = .empty,
        .common_name_slice = .empty,
        .signature_slice = .empty,
        .signature_algorithm = .ecdsa_with_SHA256,
        .pub_key_algo = .{ .curveEd25519 = {} },
        .pub_key_slice = .empty,
        .message_slice = .empty,
        .subject_alt_name_slice = .empty,
        .key_usage_slice = .empty,
        .ext_key_usage_slice = .{ .start = 0, .end = malformed_eku.len },
        .name_constraints_slice = .empty,
        .name_constraints_critical = false,
        .is_ca = false,
        .basic_constraints_path_len = null,
        .validity = .{ .not_before = 0, .not_after = 0 },
        .version = .v3,
    };

    try testing.expectError(
        error.CertificateFieldHasWrongDataType,
        parsed.allowsExtKeyUsage("\x2b\x06\x01\x05\x05\x07\x03\x01"),
    );
}

// RFC 5280 §4.2.1.10 — Name Constraints extension value can be extracted from
// a Parsed certificate structure.
test "Parsed.nameConstraints extracts extension value" {
    const nc_value = "\x30\x11\xA0\x0F\x30\x0D\x82\x0Bexample.com";
    const parsed: Parsed = .{
        .certificate = .{ .buffer = nc_value, .index = 0 },
        .issuer_slice = .empty,
        .subject_slice = .empty,
        .common_name_slice = .empty,
        .signature_slice = .empty,
        .signature_algorithm = .ecdsa_with_SHA256,
        .pub_key_algo = .{ .curveEd25519 = {} },
        .pub_key_slice = .empty,
        .message_slice = .empty,
        .subject_alt_name_slice = .empty,
        .key_usage_slice = .empty,
        .ext_key_usage_slice = .empty,
        .name_constraints_slice = .{ .start = 0, .end = nc_value.len },
        .name_constraints_critical = false,
        .is_ca = false,
        .basic_constraints_path_len = null,
        .validity = .{ .not_before = 0, .not_after = 0 },
        .version = .v3,
    };

    try testing.expectEqualSlices(u8, nc_value, parsed.nameConstraints());
}

// RFC 5280 §4.2.1.10 — absent Name Constraints returns empty slice.
test "Parsed.nameConstraints absent returns empty" {
    const parsed = parsedForNameConstraintsTest("", .empty, .empty, .empty, false);
    try testing.expectEqual(@as(usize, 0), parsed.nameConstraints().len);
}

// RFC 5280 §4.2.1.6 and service-mux-01 §3.3 — exactly one borrowed URI SAN
// is available, with no allocation and no Common Name fallback.
test "workload URI SAN: singleUriSan requires exactly one URI" {
    var buf: [256]u8 = undefined;
    var builder: TestDer = .{ .out = &buf };
    const list = builder.open(0x30);
    builder.raw("\x86\x16spiffe://example.org/a");
    builder.close(list);
    const parsed = parsedForNameConstraintsTest(
        &buf,
        .empty,
        .{ .start = 0, .end = @intCast(builder.len) },
        .empty,
        false,
    );
    try testing.expectEqualStrings("spiffe://example.org/a", try parsed.singleUriSan());

    var zero_builder: TestDer = .{ .out = &buf };
    const zero_list = zero_builder.open(0x30);
    zero_builder.raw("\x82\x0bexample.com");
    zero_builder.close(zero_list);
    const zero = parsedForNameConstraintsTest(
        &buf,
        .empty,
        .{ .start = 0, .end = @intCast(zero_builder.len) },
        .empty,
        false,
    );
    try testing.expectError(error.MissingUriSan, zero.singleUriSan());

    var two_builder: TestDer = .{ .out = &buf };
    const two_list = two_builder.open(0x30);
    two_builder.raw("\x86\x16spiffe://example.org/a");
    two_builder.raw("\x86\x16spiffe://example.org/b");
    two_builder.close(two_list);
    const two = parsedForNameConstraintsTest(
        &buf,
        .empty,
        .{ .start = 0, .end = @intCast(two_builder.len) },
        .empty,
        false,
    );
    try testing.expectError(error.MultipleUriSans, two.singleUriSan());
}

// RFC 3986 §3 and service-mux-01 §3.3 — workload URI syntax is validated
// before caller-owned authorization. No percent decoding or normalization.
test "workload URI: validation accepts canonical forms and rejects ambiguity" {
    const parsed = try validateWorkloadUri("spiffe://example.org/ns/prod");
    try testing.expectEqualStrings("spiffe", parsed.scheme);
    try testing.expectEqualStrings("example.org", parsed.trust_domain);
    try testing.expectEqualStrings("/ns/prod", parsed.path);
    _ = try validateWorkloadUri("spiffe://example.org");
    _ = try validateWorkloadUri("https://trust.example.com/a/b");

    const invalid = [_][]const u8{
        "",
        "spiffe://",
        "://example.org/a",
        "1spiffe://example.org/a",
        "spiffe://example.org/ns/prod/../admin",
        "spiffe://example.org/ns/prod//a",
        "spiffe://example.org/ns/prod/%2e%2e/admin",
        "spiffe://example.org/ns/prod/*",
        "spiffe://example.org/ns/prod/",
        "spiffe://example.org/ns//prod",
        "spiffe://example.org/ns/./prod",
        "spiffe://example.org/ns/prod?x=1",
        "spiffe://example.org/ns/prod#fragment",
        "spiffe://user@example.org/a",
        "spiffe://example.org:443/a",
        "spiffe://example..org/a",
        "spiffe://.example.org/a",
        "spiffe://example.org./a",
        "spiffe://exa mple.org/a",
        "spiffe://example.org/a\x00b",
    };
    for (invalid) |uri| {
        try testing.expectError(error.InvalidWorkloadUri, validateWorkloadUri(uri));
    }
}

// service-mux-01 §3.3 — exact and whole-path-segment prefix matches are the
// only authorization primitives. Partial segments and wildcards never match.
test "workload URI: prefix matching respects path segment boundaries" {
    const exact = "spiffe://example.org/ns/prod";
    try testing.expect(matchWorkloadUriPrefix(exact, exact));
    try testing.expect(matchWorkloadUriPrefix("spiffe://example.org/ns/prod/a", exact));
    try testing.expect(!matchWorkloadUriPrefix("spiffe://example.org/ns/prod-evil", exact));
    try testing.expect(!matchWorkloadUriPrefix("spiffe://example.org/ns/pro", exact));
    try testing.expect(!matchWorkloadUriPrefix("spiffe://other.example/ns/prod", exact));
    try testing.expect(!matchWorkloadUriPrefix("https://example.org/ns/prod", exact));
    try testing.expect(!matchWorkloadUriPrefix("spiffe://example.org/ns/prod/../admin", exact));
    try testing.expect(!matchWorkloadUriPrefix("spiffe://example.org/ns/prod//a", exact));
    try testing.expect(!matchWorkloadUriPrefix("spiffe://example.org/ns/prod/%2e%2e/admin", exact));
    try testing.expect(!matchWorkloadUriPrefix(exact, "spiffe://example.org/ns/*"));
    try testing.expect(matchWorkloadUriPrefix(exact, "spiffe://example.org/ns"));
    try testing.expect(matchWorkloadUriPrefix(exact, "spiffe://example.org"));
}

fn parsedForNameConstraintsTest(
    buffer: []const u8,
    name_constraints: Parsed.Slice,
    subject_alt_name: Parsed.Slice,
    common_name: Parsed.Slice,
    critical: bool,
) Parsed {
    return .{
        .certificate = .{ .buffer = buffer, .index = 0 },
        .issuer_slice = .empty,
        .subject_slice = .empty,
        .common_name_slice = common_name,
        .signature_slice = .empty,
        .signature_algorithm = .ecdsa_with_SHA256,
        .pub_key_algo = .{ .curveEd25519 = {} },
        .pub_key_slice = .empty,
        .message_slice = .empty,
        .subject_alt_name_slice = subject_alt_name,
        .key_usage_slice = .empty,
        .ext_key_usage_slice = .empty,
        .name_constraints_slice = name_constraints,
        .name_constraints_critical = critical,
        .is_ca = false,
        .basic_constraints_path_len = null,
        .validity = .{ .not_before = 0, .not_after = 0 },
        .version = .v3,
    };
}

fn tbsTailOffset(bytes: []const u8, tbs: der.Element) !u32 {
    const version_elem = try der.Element.parse(bytes, tbs.slice.start);
    const serial_number = if (@as(u8, @bitCast(version_elem.identifier)) == 0xa0)
        try der.Element.parse(bytes, version_elem.slice.end)
    else
        version_elem;
    const tbs_signature = try der.Element.parse(bytes, serial_number.slice.end);
    const issuer = try der.Element.parse(bytes, tbs_signature.slice.end);
    const validity = try der.Element.parse(bytes, issuer.slice.end);
    const not_before = try der.Element.parse(bytes, validity.slice.start);
    const not_after = try der.Element.parse(bytes, not_before.slice.end);
    const subject = try der.Element.parse(bytes, not_after.slice.end);
    const pub_key_info = try der.Element.parse(bytes, subject.slice.end);
    return pub_key_info.slice.end;
}

fn writeDerLength(out: []u8, pos: *usize, len: usize) void {
    if (len < 0x80) {
        out[pos.*] = @intCast(len);
        pos.* += 1;
    } else if (len <= 0xff) {
        out[pos.*] = 0x81;
        out[pos.* + 1] = @intCast(len);
        pos.* += 2;
    } else {
        out[pos.*] = 0x82;
        out[pos.* + 1] = @intCast(len >> 8);
        out[pos.* + 2] = @intCast(len & 0xff);
        pos.* += 3;
    }
}

/// Insert `fields` into the TBS tail, before an existing [3] extensions field
/// (or at the end when there is none), and rebuild the outer certificate.
fn insertTbsTailFields(out: []u8, cert_der: []const u8, fields: []const u8) ![]const u8 {
    const outer = try der.Element.parse(cert_der, 0);
    const tbs = try der.Element.parse(cert_der, outer.slice.start);
    var pos = try tbsTailOffset(cert_der, tbs);
    var insert_at = tbs.slice.end;
    while (pos < tbs.slice.end) {
        const field = try der.Element.parse(cert_der, pos);
        if (field.identifier.class == .context_specific and
            @backingInt(field.identifier.tag) == 3)
        {
            insert_at = pos;
            break;
        }
        pos = field.slice.end;
    }
    const tbs_content = cert_der[tbs.slice.start..tbs.slice.end];
    const insert_rel = insert_at - tbs.slice.start;
    const new_tbs_content_len = tbs_content.len + fields.len;
    const tbs_header_len: usize = if (new_tbs_content_len < 0x80)
        2
    else if (new_tbs_content_len <= 0xff)
        3
    else
        4;
    const new_tbs_len = tbs_header_len + new_tbs_content_len;
    const outer_rest = cert_der[tbs.slice.end..outer.slice.end];
    const new_outer_content_len = new_tbs_len + outer_rest.len;
    const outer_header_len: usize = if (new_outer_content_len < 0x80)
        2
    else if (new_outer_content_len <= 0xff)
        3
    else
        4;
    if (outer_header_len + new_outer_content_len > out.len) return error.NoSpaceLeft;

    var o: usize = 0;
    out[o] = 0x30;
    o += 1;
    writeDerLength(out, &o, new_outer_content_len);
    if (o != outer_header_len) return error.Unexpected;
    out[o] = 0x30;
    o += 1;
    writeDerLength(out, &o, new_tbs_content_len);
    if (o - outer_header_len != tbs_header_len) return error.Unexpected;
    @memcpy(out[o..][0..insert_rel], tbs_content[0..insert_rel]);
    o += insert_rel;
    @memcpy(out[o..][0..fields.len], fields);
    o += fields.len;
    @memcpy(out[o..][0 .. tbs_content.len - insert_rel], tbs_content[insert_rel..]);
    o += tbs_content.len - insert_rel;
    @memcpy(out[o..][0..outer_rest.len], outer_rest);
    o += outer_rest.len;
    return out[0..o];
}

const unique_id_issuer_1 = "\x81\x02\x00\x00";
const unique_id_subject_2 = "\x82\x02\x00\x00";
const unique_id_both = unique_id_issuer_1 ++ unique_id_subject_2;

// RFC 5280 §4.1.2.8 — optional issuerUniqueID [1] and subjectUniqueID [2]
// precede extensions [3]. They must not hide KeyUsage, EKU, or SAN.
test "parse: unique IDs before extensions still expose KU, EKU, and SAN" {
    const fixtures = @import("fixtures");
    var buf: [4096]u8 = undefined;
    const cert_der = try insertTbsTailFields(&buf, &fixtures.server_ecdsa_cert_der, unique_id_both);
    const parsed = try (Certificate{ .buffer = cert_der, .index = 0 }).parse();
    try testing.expect(parsed.key_usage_slice.end > parsed.key_usage_slice.start);
    try testing.expect(parsed.ext_key_usage_slice.end > parsed.ext_key_usage_slice.start);
    try testing.expect(parsed.subject_alt_name_slice.end > parsed.subject_alt_name_slice.start);
    try parsed.verifyHostName("ztls.server.test");
    try testing.expect(try parsed.allowsKeyUsage(0));
    try testing.expect(try parsed.allowsExtKeyUsage(
        &[_]u8{ 0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01 },
    ));
}

// RFC 5280 §4.2 — a unique ID must not make the parser skip critical
// extensions, including an unknown critical extension.
test "parse: unique IDs do not skip critical extensions" {
    const fixtures = @import("fixtures");
    for ([_][]const u8{
        unique_id_issuer_1,
        unique_id_subject_2,
        unique_id_both,
    }) |ids| {
        var buf: [4096]u8 = undefined;
        const cert_der = try insertTbsTailFields(&buf, &fixtures.extension_critical_der, ids);
        try testing.expectError(
            error.CertificateUnsupportedCriticalExtension,
            (Certificate{ .buffer = cert_der, .index = 0 }).parse(),
        );
    }
}

// RFC 5280 §4.1.2.8 — the TBS tail accepts only [1], [2], [3] in order, each
// at most once, and rejects anything else.
test "parse: malformed unique ID tails are rejected" {
    const fixtures = @import("fixtures");
    const bad_fields = [_][]const u8{
        "\x82\x02\x00\x00\x81\x02\x00\x00", // [2] before [1]
        "\x81\x02\x00\x00\x81\x02\x00\x00", // duplicate [1]
        "\x80\x02\x00\x00", // unknown [0]
        "\x83\x02\x00\x00", // primitive [3]
    };
    for (bad_fields) |fields| {
        var buf: [4096]u8 = undefined;
        const cert_der = try insertTbsTailFields(&buf, &fixtures.server_ecdsa_cert_der, fields);
        try testing.expectError(
            error.CertificateFieldHasWrongDataType,
            (Certificate{ .buffer = cert_der, .index = 0 }).parse(),
        );
    }
    var empty_buf: [4096]u8 = undefined;
    const empty_id_cert = try insertTbsTailFields(
        &empty_buf,
        &fixtures.server_ecdsa_cert_der,
        "\x81\x00", // empty BIT STRING content
    );
    try testing.expectError(
        error.CertificateHasInvalidBitString,
        (Certificate{ .buffer = empty_id_cert, .index = 0 }).parse(),
    );
}

// GIVEN a valid signature whose r or s is one byte shorter than the scalar,
// appending an extra leading zero is non-minimal DER. std's fromDer accepts
// it; every std-fallback ECDSA chain verification must reject it as
// CertificateSignatureInvalid, including mixed curve/hash pairings.
fn padFirstDerInteger(out: []u8, encoded: []const u8, scalar_length: usize) ?[]const u8 {
    if (encoded.len < 8 or encoded[0] != 0x30 or encoded[1] != encoded.len - 2) return null;
    var i: usize = 2;
    var o: usize = 2;
    @memcpy(out[0..2], encoded[0..2]);
    var padded = false;
    for (0..2) |_| {
        if (i + 2 > encoded.len or encoded[i] != 0x02) return null;
        const len: usize = encoded[i + 1];
        if (len == 0 or i + 2 + len > encoded.len) return null;
        const body = encoded[i + 2 ..][0..len];
        if (!padded and len < scalar_length and body[0] & 0x80 == 0) {
            if (o + 3 + len > out.len) return null;
            out[o] = 0x02;
            out[o + 1] = @intCast(len + 1);
            out[o + 2] = 0x00;
            @memcpy(out[o + 3 ..][0..len], body);
            o += 3 + len;
            padded = true;
        } else {
            if (o + 2 + len > out.len) return null;
            @memcpy(out[o..][0 .. 2 + len], encoded[i..][0 .. 2 + len]);
            o += 2 + len;
        }
        i += 2 + len;
    }
    if (i != encoded.len or !padded or o - 2 >= 0x80) return null;
    out[1] = @intCast(o - 2);
    return out[0..o];
}

fn expectPaddedDerRejected(
    comptime Curve: type,
    comptime Hash: type,
    comptime named_curve: NamedCurve,
    seed_bytes: []const u8,
) !void {
    const Ecdsa = crypto.sign.ecdsa.Ecdsa(Curve, Hash);
    const msg = "strict ECDSA DER test message";
    const scalar_len = Curve.scalar.encoded_length;
    if (seed_bytes.len != scalar_len) return error.TestUnexpectedResult;
    var seed: [scalar_len]u8 = undefined;
    @memcpy(&seed, seed_bytes);
    const kp = Ecdsa.KeyPair.generateDeterministic(seed) catch return error.TestUnexpectedResult;
    const sig = kp.sign(msg, null) catch return error.TestUnexpectedResult;
    var der_buf: [Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
    const sig_der = sig.toDer(&der_buf);
    var padded_buf: [Ecdsa.Signature.der_encoded_length_max + 2]u8 = undefined;
    const padded = padFirstDerInteger(&padded_buf, sig_der, scalar_len) orelse
        return error.TestUnexpectedResult;

    const uncompressed = kp.public_key.toUncompressedSec1();
    const compressed = kp.public_key.toCompressedSec1();
    for ([_][]const u8{ &uncompressed, &compressed }) |pub_key| {
        const algo: Parsed.PubKeyAlgo = .{ .X9_62_id_ecPublicKey = named_curve };
        try verify_ecdsa(Hash, msg, sig_der, algo, pub_key);
        try testing.expectError(
            error.CertificateSignatureInvalid,
            verify_ecdsa(Hash, msg, padded, algo, pub_key),
        );
    }
}

// RFC 3279 §2.2.1 — chain ECDSA signatures on the std fallback are strict
// DER, matching the backend path for every curve/hash width pairing.
test "verify_ecdsa: padded DER rejected for matched and mixed curve/hash pairings" {
    // Deterministic seeds chosen so one signature INTEGER is shorter than the
    // scalar width, leaving room for a non-minimal leading zero pad.
    try expectPaddedDerRejected(
        crypto.ecc.P256,
        crypto.hash.sha2.Sha256,
        .X9_62_prime256v1,
        &.{ 187, 204, 221, 238, 255, 16, 33, 50, 67, 84, 101, 118, 135, 152, 169, 186, 203, 220, 237, 254, 15, 32, 49, 66, 83, 100, 117, 134, 151, 168, 185, 202 },
    );
    try expectPaddedDerRejected(
        crypto.ecc.P256,
        crypto.hash.sha2.Sha384,
        .X9_62_prime256v1,
        &.{ 38, 55, 72, 89, 106, 123, 140, 157, 174, 191, 208, 225, 242, 3, 20, 37, 54, 71, 88, 105, 122, 139, 156, 173, 190, 207, 224, 241, 2, 19, 36, 53 },
    );
    try expectPaddedDerRejected(
        crypto.ecc.P384,
        crypto.hash.sha2.Sha384,
        .secp384r1,
        &.{ 58, 75, 92, 109, 126, 143, 160, 177, 194, 211, 228, 245, 6, 23, 40, 57, 74, 91, 108, 125, 142, 159, 176, 193, 210, 227, 244, 5, 22, 39, 56, 73, 90, 107, 124, 141, 158, 175, 192, 209, 226, 243, 4, 21, 38, 55, 72, 89 },
    );
    try expectPaddedDerRejected(
        crypto.ecc.P384,
        crypto.hash.sha2.Sha256,
        .secp384r1,
        &.{ 128, 145, 162, 179, 196, 213, 230, 247, 8, 25, 42, 59, 76, 93, 110, 127, 144, 161, 178, 195, 212, 229, 246, 7, 24, 41, 58, 75, 92, 109, 126, 143, 160, 177, 194, 211, 228, 245, 6, 23, 40, 57, 74, 91, 108, 125, 142, 159 },
    );
}

// RFC 5280 §4.2.1.10 — permitted dNSName subtrees constrain subordinate DNS SANs.
test "Parsed.verifyNameConstraints: DNS permitted subtree" {
    const constraints = "\x30\x11\xA0\x0F\x30\x0D\x82\x0Bexample.com";
    const san = "\x30\x10\x82\x0Eok.example.com";
    const ca = parsedForNameConstraintsTest(
        constraints,
        .{ .start = 0, .end = constraints.len },
        .empty,
        .empty,
        true,
    );
    const leaf = parsedForNameConstraintsTest(
        san,
        .empty,
        .{ .start = 0, .end = san.len },
        .empty,
        false,
    );
    try ca.verifyNameConstraints(leaf);
}

// RFC 5280 §4.2.1.10 — a subordinate outside a permitted dNSName subtree fails.
test "Parsed.verifyNameConstraints: DNS permitted subtree mismatch" {
    const constraints = "\x30\x11\xA0\x0F\x30\x0D\x82\x0Bexample.com";
    const san = "\x30\x0E\x82\x0Coutside.test";
    const ca = parsedForNameConstraintsTest(
        constraints,
        .{ .start = 0, .end = constraints.len },
        .empty,
        .empty,
        true,
    );
    const leaf = parsedForNameConstraintsTest(
        san,
        .empty,
        .{ .start = 0, .end = san.len },
        .empty,
        false,
    );
    try testing.expectError(
        error.CertificateNameConstraintViolation,
        ca.verifyNameConstraints(leaf),
    );
}

// RFC 5280 §4.2.1.10 — excluded dNSName subtrees override otherwise valid names.
test "Parsed.verifyNameConstraints: DNS excluded subtree" {
    const constraints = "\x30\x15\xA1\x13\x30\x11\x82\x0Fbad.example.com";
    const san = "\x30\x11\x82\x0Fbad.example.com";
    const ca = parsedForNameConstraintsTest(
        constraints,
        .{ .start = 0, .end = constraints.len },
        .empty,
        .empty,
        true,
    );
    const leaf = parsedForNameConstraintsTest(
        san,
        .empty,
        .{ .start = 0, .end = san.len },
        .empty,
        false,
    );
    try testing.expectError(
        error.CertificateNameConstraintViolation,
        ca.verifyNameConstraints(leaf),
    );
}

// RFC 5280 §4.2.1.10 — a zero-length dNSName constraint matches every DNS
// name ("adding zero or more labels"), so an excluded empty dNSName rejects
// any leaf DNS SAN (#154; OpenSSL nc_dns: "Empty matches everything").
test "Parsed.verifyNameConstraints: zero-length excluded dNSName rejects any DNS SAN" {
    const constraints = "\x30\x06\xA1\x04\x30\x02\x82\x00";
    const san = "\x30\x10\x82\x0Evictim.example";
    const ca = parsedForNameConstraintsTest(
        constraints,
        .{ .start = 0, .end = constraints.len },
        .empty,
        .empty,
        true,
    );
    const leaf = parsedForNameConstraintsTest(
        san,
        .empty,
        .{ .start = 0, .end = san.len },
        .empty,
        false,
    );
    try testing.expectError(
        error.CertificateNameConstraintViolation,
        ca.verifyNameConstraints(leaf),
    );
}

// RFC 5280 §4.2.1.10 — the zero-length exclusion also binds the Common Name
// that name-constraint checking uses when SAN is absent (#154). Hostname
// verification itself never falls back to Common Name.
test "Parsed.verifyNameConstraints: zero-length excluded dNSName rejects SAN-absent Common Name" {
    const constraints = "\x30\x06\xA1\x04\x30\x02\x82\x00";
    const common_name = "victim.example";
    const ca = parsedForNameConstraintsTest(
        constraints,
        .{ .start = 0, .end = constraints.len },
        .empty,
        .empty,
        true,
    );
    const leaf = parsedForNameConstraintsTest(
        common_name,
        .empty,
        .empty,
        .{ .start = 0, .end = common_name.len },
        false,
    );
    try testing.expectError(
        error.CertificateNameConstraintViolation,
        ca.verifyNameConstraints(leaf),
    );
}

// RFC 5280 §4.2.1.10 — unlike dNSName, zero-length rfc822Name and URI
// constraints match NOTHING: the RFC defines rfc822Name constraints only as
// mailbox/host/leading-dot-domain forms and URI constraints as fully
// qualified host/domain forms, and OpenSSL 3.6.5 accepts a leaf under an
// empty excluded rfc822Name or URI constraint (verified locally with
// hand-patched, root-re-signed intermediates; nc_email/nc_uri have no empty
// check). tls matches OpenSSL; do not "fix" these to match dNSName (#154).
test "Parsed.verifyNameConstraints: zero-length excluded rfc822Name and URI match nothing" {
    for ([_][]const u8{
        "\x30\x06\xA1\x04\x30\x02\x81\x00", // excluded rfc822Name ""
        "\x30\x06\xA1\x04\x30\x02\x86\x00", // excluded URI ""
    }) |constraints| {
        const ca = parsedForNameConstraintsTest(
            constraints,
            .{ .start = 0, .end = @intCast(constraints.len) },
            .empty,
            .empty,
            true,
        );
        const email_san = "\x30\x12\x81\x10user@example.com";
        const email_leaf = parsedForNameConstraintsTest(
            email_san,
            .empty,
            .{ .start = 0, .end = email_san.len },
            .empty,
            false,
        );
        try ca.verifyNameConstraints(email_leaf);
        const uri_san = "\x30\x17\x86\x15https://example.com/x";
        const uri_leaf = parsedForNameConstraintsTest(
            uri_san,
            .empty,
            .{ .start = 0, .end = uri_san.len },
            .empty,
            false,
        );
        try ca.verifyNameConstraints(uri_leaf);
    }
}

// RFC 5280 §4.2.1.10 — a permitted zero-length dNSName admits every DNS name
// (#154; OpenSSL accepts the same chain with `openssl verify`).
test "Parsed.verifyNameConstraints: zero-length permitted dNSName accepts any DNS SAN" {
    const constraints = "\x30\x06\xA0\x04\x30\x02\x82\x00";
    const san = "\x30\x10\x82\x0Evictim.example";
    const ca = parsedForNameConstraintsTest(
        constraints,
        .{ .start = 0, .end = constraints.len },
        .empty,
        .empty,
        true,
    );
    const leaf = parsedForNameConstraintsTest(
        san,
        .empty,
        .{ .start = 0, .end = san.len },
        .empty,
        false,
    );
    try ca.verifyNameConstraints(leaf);
}

// RFC 5280 §4.2.1.10 — a wildcard SAN covers every single-label name under
// its suffix, so an exclusion exactly one label below the suffix intersects
// the wildcard's expansion set and must reject it (#156).
test "Parsed.verifyNameConstraints: wildcard SAN one label under excluded dNSName" {
    const constraints = "\x30\x18\xA1\x16\x30\x14\x82\x12secret.example.com";
    const san = "\x30\x0F\x82\x0D*.example.com";
    const ca = parsedForNameConstraintsTest(
        constraints,
        .{ .start = 0, .end = constraints.len },
        .empty,
        .empty,
        true,
    );
    const leaf = parsedForNameConstraintsTest(
        san,
        .empty,
        .{ .start = 0, .end = san.len },
        .empty,
        false,
    );
    try testing.expectError(
        error.CertificateNameConstraintViolation,
        ca.verifyNameConstraints(leaf),
    );
}

// RFC 5280 §4.2.1.10 — an exclusion of the wildcard suffix itself, or of a
// leading-dot ancestor, also rejects the wildcard SAN (#156).
test "Parsed.verifyNameConstraints: wildcard SAN under excluded ancestors" {
    const san = "\x30\x0F\x82\x0D*.example.com";
    for ([_][]const u8{
        "\x30\x11\xA1\x0F\x30\x0D\x82\x0Bexample.com", // excluded example.com
        "\x30\x12\xA1\x10\x30\x0E\x82\x0C.example.com", // excluded .example.com
    }) |constraints| {
        const ca = parsedForNameConstraintsTest(
            constraints,
            .{ .start = 0, .end = @intCast(constraints.len) },
            .empty,
            .empty,
            true,
        );
        const leaf = parsedForNameConstraintsTest(
            san,
            .empty,
            .{ .start = 0, .end = @intCast(san.len) },
            .empty,
            false,
        );
        try testing.expectError(
            error.CertificateNameConstraintViolation,
            ca.verifyNameConstraints(leaf),
        );
    }
}

// RFC 5280 §4.2.1.10 — a wildcard whose suffix is unrelated to the exclusion
// is not rejected: no single-label expansion falls inside the excluded
// subtree (#156).
test "Parsed.verifyNameConstraints: wildcard SAN unrelated to excluded dNSName passes" {
    const constraints = "\x30\x17\xA1\x15\x30\x13\x82\x11secret.other.test";
    const san = "\x30\x0F\x82\x0D*.example.com";
    const ca = parsedForNameConstraintsTest(
        constraints,
        .{ .start = 0, .end = constraints.len },
        .empty,
        .empty,
        true,
    );
    const leaf = parsedForNameConstraintsTest(
        san,
        .empty,
        .{ .start = 0, .end = san.len },
        .empty,
        false,
    );
    try ca.verifyNameConstraints(leaf);
}

// RFC 5280 §4.2.1.10 — the literal SAN under the same exclusion keeps
// rejecting, and permitted-subtree handling of wildcards is unchanged: the
// wildcard matches a permitted suffix but not a permitted single host (#156).
test "Parsed.verifyNameConstraints: literal SAN excluded and permitted wildcard semantics unchanged" {
    const excluded = "\x30\x18\xA1\x16\x30\x14\x82\x12secret.example.com";
    const literal_san = "\x30\x14\x82\x12secret.example.com";
    const ca_excl = parsedForNameConstraintsTest(
        excluded,
        .{ .start = 0, .end = excluded.len },
        .empty,
        .empty,
        true,
    );
    const literal_leaf = parsedForNameConstraintsTest(
        literal_san,
        .empty,
        .{ .start = 0, .end = literal_san.len },
        .empty,
        false,
    );
    try testing.expectError(
        error.CertificateNameConstraintViolation,
        ca_excl.verifyNameConstraints(literal_leaf),
    );

    const wild_san = "\x30\x0F\x82\x0D*.example.com";
    const wild_leaf = parsedForNameConstraintsTest(
        wild_san,
        .empty,
        .{ .start = 0, .end = wild_san.len },
        .empty,
        false,
    );
    // Permitted example.com admits the wildcard via suffix match.
    const perm_suffix = "\x30\x11\xA0\x0F\x30\x0D\x82\x0Bexample.com";
    const ca_perm_suffix = parsedForNameConstraintsTest(
        perm_suffix,
        .{ .start = 0, .end = perm_suffix.len },
        .empty,
        .empty,
        true,
    );
    try ca_perm_suffix.verifyNameConstraints(wild_leaf);
    // Permitted secret.example.com does not: the wildcard is not that host.
    const perm_host = "\x30\x18\xA0\x16\x30\x14\x82\x12secret.example.com";
    const ca_perm_host = parsedForNameConstraintsTest(
        perm_host,
        .{ .start = 0, .end = perm_host.len },
        .empty,
        .empty,
        true,
    );
    try testing.expectError(
        error.CertificateNameConstraintViolation,
        ca_perm_host.verifyNameConstraints(wild_leaf),
    );
}

// RFC 5280 §6.1.4 — every supported SAN value is checked, not just the name
// that matched the caller's hostname policy.
test "Parsed.verifyNameConstraints: mixed DNS SAN violation is rejected" {
    const constraints = "\x30\x15\xA1\x13\x30\x11\x82\x0Fbad.example.com";
    const san = "\x30\x21\x82\x0Eok.example.com\x82\x0Fbad.example.com";
    const ca = parsedForNameConstraintsTest(
        constraints,
        .{ .start = 0, .end = constraints.len },
        .empty,
        .empty,
        true,
    );
    const leaf = parsedForNameConstraintsTest(
        san,
        .empty,
        .{ .start = 0, .end = san.len },
        .empty,
        false,
    );
    try testing.expectError(
        error.CertificateNameConstraintViolation,
        ca.verifyNameConstraints(leaf),
    );
}

// RFC 5280 §4.2.1.10 — when subjectAltName is absent, name-constraint
// checking applies DNS constraints to the subject Common Name. Hostname
// verification itself never falls back to Common Name.
test "Parsed.verifyNameConstraints: DNS Common Name when SAN is absent" {
    const constraints = "\x30\x11\xA0\x0F\x30\x0D\x82\x0Bexample.com";
    const common_name = "ok.example.com";
    const ca = parsedForNameConstraintsTest(
        constraints,
        .{ .start = 0, .end = constraints.len },
        .empty,
        .empty,
        true,
    );
    const leaf = parsedForNameConstraintsTest(
        common_name,
        .empty,
        .empty,
        .{ .start = 0, .end = common_name.len },
        false,
    );
    try ca.verifyNameConstraints(leaf);
}

// RFC 5280 §4.2.1.10 — iPAddress constraints are address-and-mask subtrees.
test "Parsed.verifyNameConstraints: IP permitted subnet" {
    const constraints = "\x30\x0E\xA0\x0C\x30\x0A\x87\x08\x7F\x00\x00\x00\xFF\xFF\xFF\x00";
    const san = "\x30\x06\x87\x04\x7F\x00\x00\x01";
    const ca = parsedForNameConstraintsTest(
        constraints,
        .{ .start = 0, .end = constraints.len },
        .empty,
        .empty,
        true,
    );
    const leaf = parsedForNameConstraintsTest(
        san,
        .empty,
        .{ .start = 0, .end = san.len },
        .empty,
        false,
    );
    try ca.verifyNameConstraints(leaf);
}

const ipv4_excluded_10_8 = "\x30\x0E\xA1\x0C\x30\x0A\x87\x08\x0A\x00\x00\x00\xFF\x00\x00\x00";
const ipv4_permitted_10_8 = "\x30\x0E\xA0\x0C\x30\x0A\x87\x08\x0A\x00\x00\x00\xFF\x00\x00\x00";
const ip_san_10_0_0_1 = "\x30\x06\x87\x04\x0A\x00\x00\x01";
const ip_san_mapped_10_0_0_1 = "\x30\x12\x87\x10\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\xFF\xFF\x0A\x00\x00\x01";
const ip_san_mapped_192_0_2_1 = "\x30\x12\x87\x10\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\xFF\xFF\xC0\x00\x02\x01";

// RFC 5280 §4.2.1.10, RFC 4291 §2.2.3 — an IPv4-mapped IPv6 SAN is the IPv4
// address for a constraint expressed in IPv4 form. An excluded IPv4 subtree
// must reject the same address spelled as a mapped IPv6 SAN.
test "Parsed.verifyNameConstraints: excluded IPv4 subtree binds IPv4-mapped SAN" {
    const ca = parsedForNameConstraintsTest(
        ipv4_excluded_10_8,
        .{ .start = 0, .end = ipv4_excluded_10_8.len },
        .empty,
        .empty,
        true,
    );
    for ([_][]const u8{ ip_san_10_0_0_1, ip_san_mapped_10_0_0_1 }) |san| {
        const leaf = parsedForNameConstraintsTest(
            san,
            .empty,
            .{ .start = 0, .end = @intCast(san.len) },
            .empty,
            false,
        );
        try testing.expectError(
            error.CertificateNameConstraintViolation,
            ca.verifyNameConstraints(leaf),
        );
    }
}

// RFC 5280 §4.2.1.10, RFC 4291 §2.2.3 — the same normalization applies to a
// permitted IPv4 subtree: mapped SANs inside pass, mapped SANs outside fail.
test "Parsed.verifyNameConstraints: permitted IPv4 subtree binds IPv4-mapped SAN" {
    const ca = parsedForNameConstraintsTest(
        ipv4_permitted_10_8,
        .{ .start = 0, .end = ipv4_permitted_10_8.len },
        .empty,
        .empty,
        true,
    );
    for ([_][]const u8{ ip_san_10_0_0_1, ip_san_mapped_10_0_0_1 }) |san| {
        const leaf = parsedForNameConstraintsTest(
            san,
            .empty,
            .{ .start = 0, .end = @intCast(san.len) },
            .empty,
            false,
        );
        try ca.verifyNameConstraints(leaf);
    }
    const outside = parsedForNameConstraintsTest(
        ip_san_mapped_192_0_2_1,
        .empty,
        .{ .start = 0, .end = ip_san_mapped_192_0_2_1.len },
        .empty,
        false,
    );
    try testing.expectError(
        error.CertificateNameConstraintViolation,
        ca.verifyNameConstraints(outside),
    );
}

// RFC 5280 §4.2.1.10, RFC 4291 §2.2.3 — an IPv4-mapped IPv6 constraint also
// covers the four-octet IPv4 spelling of the same address.
test "Parsed.verifyNameConstraints: IPv4-mapped IPv6 subtree binds IPv4 SAN" {
    const constraints = "\x30\x26\xA0\x24\x30\x22\x87\x20" ++
        "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xFF\xFF\x0A\x00\x00\x00" ++
        "\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x00\x00\x00";
    const ca = parsedForNameConstraintsTest(
        constraints,
        .{ .start = 0, .end = constraints.len },
        .empty,
        .empty,
        true,
    );
    const leaf = parsedForNameConstraintsTest(
        ip_san_10_0_0_1,
        .empty,
        .{ .start = 0, .end = ip_san_10_0_0_1.len },
        .empty,
        false,
    );
    try ca.verifyNameConstraints(leaf);
}

// A plain IPv6 constraint (including ::/0) does not cover an IPv4 SAN.
test "Parsed.verifyNameConstraints: IPv6 subtree does not bind IPv4 SAN" {
    const constraints = "\x30\x26\xA0\x24\x30\x22\x87\x20" ++
        "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
        "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00";
    const ca = parsedForNameConstraintsTest(
        constraints,
        .{ .start = 0, .end = constraints.len },
        .empty,
        .empty,
        true,
    );
    const leaf = parsedForNameConstraintsTest(
        ip_san_10_0_0_1,
        .empty,
        .{ .start = 0, .end = ip_san_10_0_0_1.len },
        .empty,
        false,
    );
    try testing.expectError(
        error.CertificateNameConstraintViolation,
        ca.verifyNameConstraints(leaf),
    );
}

// An excluded ::/0 must not reject an IPv4 SAN permitted by an IPv4 subtree.
test "Parsed.verifyNameConstraints: IPv6 exclusion leaves IPv4 permitted subtree intact" {
    const constraints = "\x30\x34" ++
        "\xA0\x0C\x30\x0A\x87\x08\x0A\x00\x00\x00\xFF\x00\x00\x00" ++
        "\xA1\x24\x30\x22\x87\x20" ++
        "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
        "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00";
    const ca = parsedForNameConstraintsTest(
        constraints,
        .{ .start = 0, .end = constraints.len },
        .empty,
        .empty,
        true,
    );
    const leaf = parsedForNameConstraintsTest(
        ip_san_10_0_0_1,
        .empty,
        .{ .start = 0, .end = ip_san_10_0_0_1.len },
        .empty,
        false,
    );
    try ca.verifyNameConstraints(leaf);
}

// RFC 5280 §6.1.4 — permitted subtrees are maintained per name type; an IP
// permitted subtree does not constrain a subordinate's DNS names.
test "Parsed.verifyNameConstraints: permitted subtrees are type-specific" {
    const constraints = "\x30\x0E\xA0\x0C\x30\x0A\x87\x08\x7F\x00\x00\x00\xFF\xFF\xFF\x00";
    const san = "\x30\x0E\x82\x0Coutside.test";
    const ca = parsedForNameConstraintsTest(
        constraints,
        .{ .start = 0, .end = constraints.len },
        .empty,
        .empty,
        true,
    );
    const leaf = parsedForNameConstraintsTest(
        san,
        .empty,
        .{ .start = 0, .end = san.len },
        .empty,
        false,
    );
    try ca.verifyNameConstraints(leaf);
}

// RFC 5280 §4.2.1.10 — rfc822Name constraints match the mailbox domain.
test "Parsed.verifyNameConstraints: email permitted subtree" {
    const constraints = "\x30\x11\xA0\x0F\x30\x0D\x81\x0Bexample.com";
    const san = "\x30\x12\x81\x10user@example.com";
    const ca = parsedForNameConstraintsTest(
        constraints,
        .{ .start = 0, .end = constraints.len },
        .empty,
        .empty,
        true,
    );
    const leaf = parsedForNameConstraintsTest(
        san,
        .empty,
        .{ .start = 0, .end = san.len },
        .empty,
        false,
    );
    try ca.verifyNameConstraints(leaf);
}

// RFC 5280 §4.2.1.10 — an rfc822Name constraint with a mailbox compares the
// local part exactly and the domain case-insensitively.
test "Parsed.verifyNameConstraints: email mailbox local part is case-sensitive" {
    const constraints = "\x30\x12\xA0\x10\x30\x0E\x81\x0CUser@EXAMPLE";
    const san = "\x30\x0E\x81\x0Cuser@example";
    const ca = parsedForNameConstraintsTest(
        constraints,
        .{ .start = 0, .end = constraints.len },
        .empty,
        .empty,
        true,
    );
    const leaf = parsedForNameConstraintsTest(
        san,
        .empty,
        .{ .start = 0, .end = san.len },
        .empty,
        false,
    );
    try testing.expectError(
        error.CertificateNameConstraintViolation,
        ca.verifyNameConstraints(leaf),
    );
}

// RFC 5280 §4.2.1.10 — URI constraints apply to the host portion.
test "Parsed.verifyNameConstraints: URI excluded subtree" {
    const constraints = "\x30\x15\xA1\x13\x30\x11\x86\x0Fbad.example.com";
    const san = "\x30\x1B\x86\x19https://bad.example.com/a";
    const ca = parsedForNameConstraintsTest(
        constraints,
        .{ .start = 0, .end = constraints.len },
        .empty,
        .empty,
        true,
    );
    const leaf = parsedForNameConstraintsTest(
        san,
        .empty,
        .{ .start = 0, .end = san.len },
        .empty,
        false,
    );
    try testing.expectError(
        error.CertificateNameConstraintViolation,
        ca.verifyNameConstraints(leaf),
    );
}

// RFC 5280 §4.2.1.10 / RFC 3986 §3.2 — URI constraints use the authority host,
// not userinfo, when matching the URI GeneralName form.
test "Parsed.verifyNameConstraints: URI strips userinfo before host matching" {
    const constraints = "\x30\x15\xA1\x13\x30\x11\x86\x0Fbad.example.com";
    const san = "\x30\x25\x86\x23https://user:pass@bad.example.com/a";
    const ca = parsedForNameConstraintsTest(
        constraints,
        .{ .start = 0, .end = constraints.len },
        .empty,
        .empty,
        true,
    );
    const leaf = parsedForNameConstraintsTest(
        san,
        .empty,
        .{ .start = 0, .end = san.len },
        .empty,
        false,
    );
    try testing.expectError(
        error.CertificateNameConstraintViolation,
        ca.verifyNameConstraints(leaf),
    );
}

// RFC 5280 §4.2.1.10 — an explicitly encoded minimum of zero is equivalent to
// the DEFAULT value and must not make a supported GeneralSubtree unsupported.
test "Parsed.verifyNameConstraints: explicit minimum zero is accepted" {
    const constraints = "\x30\x14\xA0\x12\x30\x10\x82\x0Bexample.com\x80\x01\x00";
    const san = "\x30\x10\x82\x0Eok.example.com";
    const ca = parsedForNameConstraintsTest(
        constraints,
        .{ .start = 0, .end = constraints.len },
        .empty,
        .empty,
        true,
    );
    const leaf = parsedForNameConstraintsTest(
        san,
        .empty,
        .{ .start = 0, .end = san.len },
        .empty,
        false,
    );
    try ca.verifyNameConstraints(leaf);
}

// RFC 5280 §4.2.1.10 — critical Name Constraints must be processed; unsupported
// critical GeneralName forms are rejected instead of silently ignored.
test "Parsed.verifyNameConstraints: critical unsupported subtree is rejected" {
    const constraints = "\x30\x08\xA0\x06\x30\x04\xA4\x02\x30\x00";
    const san = "\x30\x10\x82\x0Eok.example.com";
    const ca = parsedForNameConstraintsTest(
        constraints,
        .{ .start = 0, .end = constraints.len },
        .empty,
        .empty,
        true,
    );
    const leaf = parsedForNameConstraintsTest(
        san,
        .empty,
        .{ .start = 0, .end = san.len },
        .empty,
        false,
    );
    try testing.expectError(
        error.CertificateNameConstraintUnsupported,
        ca.verifyNameConstraints(leaf),
    );
}

// RFC 5280 §4.2 — non-critical unsupported extensions are outside the relying
// party's required processing set; supported constraints are still enforced.
test "Parsed.verifyNameConstraints: non-critical unsupported subtree is ignored" {
    const constraints = "\x30\x08\xA0\x06\x30\x04\xA4\x02\x30\x00";
    const san = "\x30\x10\x82\x0Eok.example.com";
    const ca = parsedForNameConstraintsTest(
        constraints,
        .{ .start = 0, .end = constraints.len },
        .empty,
        .empty,
        false,
    );
    const leaf = parsedForNameConstraintsTest(
        san,
        .empty,
        .{ .start = 0, .end = san.len },
        .empty,
        false,
    );
    try ca.verifyNameConstraints(leaf);
}

pub const ParseError = der.Element.ParseError || ParseVersionError || ParseTimeError || ParseEnumError ||
    ParseBitStringError || error{
    CertificateUnsupportedCriticalExtension,
    CertificateHasDuplicateExtension,
};

fn requireCertificateSequence(element: der.Element) ParseError!void {
    if (element.identifier.class != .universal or
        element.identifier.tag != .sequence or
        element.identifier.pc != .constructed)
        return error.CertificateFieldHasWrongDataType;
}

fn parseBounded(
    bytes: []const u8,
    index: u32,
    parent_end: u32,
) ParseError!der.Element {
    if (index > parent_end) return error.CertificateFieldHasInvalidLength;
    const element = try der.Element.parse(bytes, index);
    if (element.slice.end > parent_end) return error.CertificateFieldHasInvalidLength;
    return element;
}

pub fn parse(cert: Certificate) ParseError!Parsed {
    const cert_bytes = cert.buffer;
    const certificate = try der.Element.parse(cert_bytes, cert.index);
    try requireCertificateSequence(certificate);
    // The outer SEQUENCE must fill the caller's certificate slice: trailing
    // bytes are unsigned output and would let two DER strings verify as one
    // certificate.
    if (certificate.slice.end != cert_bytes.len) return error.CertificateFieldHasInvalidLength;
    const tbs_certificate = try parseBounded(
        cert_bytes,
        certificate.slice.start,
        certificate.slice.end,
    );
    try requireCertificateSequence(tbs_certificate);
    const version_elem = try parseBounded(
        cert_bytes,
        tbs_certificate.slice.start,
        tbs_certificate.slice.end,
    );
    const version = try parseVersion(cert_bytes, version_elem);
    const serial_number = if (@as(u8, @bitCast(version_elem.identifier)) == 0xa0)
        try parseBounded(cert_bytes, version_elem.slice.end, tbs_certificate.slice.end)
    else
        version_elem;
    // RFC 5280, section 4.1.2.3:
    // "This field MUST contain the same algorithm identifier as
    // the signatureAlgorithm field in the sequence Certificate."
    const tbs_signature = try parseBounded(
        cert_bytes,
        serial_number.slice.end,
        tbs_certificate.slice.end,
    );
    try requireCertificateSequence(tbs_signature);
    const issuer = try parseBounded(
        cert_bytes,
        tbs_signature.slice.end,
        tbs_certificate.slice.end,
    );
    const validity = try parseBounded(cert_bytes, issuer.slice.end, tbs_certificate.slice.end);
    const not_before = try parseBounded(cert_bytes, validity.slice.start, validity.slice.end);
    const not_before_utc = try parseTime(cert, not_before);
    const not_after = try parseBounded(cert_bytes, not_before.slice.end, validity.slice.end);
    const not_after_utc = try parseTime(cert, not_after);
    const subject = try parseBounded(
        cert_bytes,
        validity.slice.end,
        tbs_certificate.slice.end,
    );

    const pub_key_info = try parseBounded(
        cert_bytes,
        subject.slice.end,
        tbs_certificate.slice.end,
    );
    const pub_key_signature_algorithm = try parseBounded(
        cert_bytes,
        pub_key_info.slice.start,
        pub_key_info.slice.end,
    );
    const pub_key_algo_elem = try parseBounded(
        cert_bytes,
        pub_key_signature_algorithm.slice.start,
        pub_key_signature_algorithm.slice.end,
    );
    const pub_key_algo: Parsed.PubKeyAlgo = switch (try parseAlgorithmCategory(
        cert_bytes,
        pub_key_algo_elem,
    )) {
        .rsaEncryption => rsa_encryption: {
            try parseRsaEncryptionParameters(
                cert_bytes,
                pub_key_algo_elem.slice.end,
                pub_key_signature_algorithm.slice.end,
            );
            break :rsa_encryption .rsaEncryption;
        },
        .rsassa_pss => .{
            // RFC 4055 §3.1 — absent parameters mean an unrestricted key.
            .rsassa_pss = if (pub_key_algo_elem.slice.end == pub_key_signature_algorithm.slice.end)
                null
            else
                try parseRsaPssParameters(
                    cert_bytes,
                    pub_key_algo_elem.slice.end,
                    pub_key_signature_algorithm.slice.end,
                ),
        },
        .X9_62_id_ecPublicKey => pub_key_algo: {
            // RFC 5480 Section 2.1.1.1 Named Curve
            // ECParameters ::= CHOICE {
            //   namedCurve         OBJECT IDENTIFIER
            //   -- implicitCurve   NULL
            //   -- specifiedCurve  SpecifiedECDomain
            // }
            const params_elem = try parseBounded(
                cert_bytes,
                pub_key_algo_elem.slice.end,
                pub_key_signature_algorithm.slice.end,
            );
            const named_curve = try parseNamedCurve(cert_bytes, params_elem);
            break :pub_key_algo .{ .X9_62_id_ecPublicKey = named_curve };
        },
        .curveEd25519 => .curveEd25519,
        // RFC 9881 §2 — the parameters field MUST be absent. A NULL or any
        // other AlgorithmIdentifier parameter is a malformed ML-DSA SPKI.
        .ml_dsa_44 => ml_dsa_public_key: {
            if (pub_key_algo_elem.slice.end != pub_key_signature_algorithm.slice.end)
                return error.CertificateFieldHasWrongDataType;
            break :ml_dsa_public_key .ml_dsa_44;
        },
        .ml_dsa_65 => ml_dsa_public_key: {
            if (pub_key_algo_elem.slice.end != pub_key_signature_algorithm.slice.end)
                return error.CertificateFieldHasWrongDataType;
            break :ml_dsa_public_key .ml_dsa_65;
        },
        .ml_dsa_87 => ml_dsa_public_key: {
            if (pub_key_algo_elem.slice.end != pub_key_signature_algorithm.slice.end)
                return error.CertificateFieldHasWrongDataType;
            break :ml_dsa_public_key .ml_dsa_87;
        },
    };
    const pub_key_elem = try parseBounded(
        cert_bytes,
        pub_key_signature_algorithm.slice.end,
        pub_key_info.slice.end,
    );
    const pub_key = try parseBitString(cert, pub_key_elem);

    // The same walk the public `subjectAttributes` iterator exposes, so the
    // engine's own convenience cannot drift from the primitive.
    var common_name = der.Element.Slice.empty;
    var attribute_it: NameIterator = .initRange(cert_bytes, subject.slice.start, subject.slice.end);
    while (try attribute_it.nextRaw()) |entry| {
        if (entry.attribute == .commonName) common_name = entry.value;
    }

    const sig_algo = try parseBounded(
        cert_bytes,
        tbs_certificate.slice.end,
        certificate.slice.end,
    );
    try requireCertificateSequence(sig_algo);
    const signature_algorithm = try parseSignatureAlgorithmIdentifier(cert_bytes, sig_algo);
    const sig_elem = try parseBounded(cert_bytes, sig_algo.slice.end, certificate.slice.end);
    const signature = try parseBitString(cert, sig_elem);
    if (sig_elem.slice.end != certificate.slice.end)
        return error.CertificateFieldHasInvalidLength;
    if (!mem.eql(
        u8,
        cert_bytes[tbs_signature.slice.start..tbs_signature.slice.end],
        cert_bytes[sig_algo.slice.start..sig_algo.slice.end],
    )) {
        return error.CertificateFieldHasWrongDataType;
    }

    // RFC 5280 §4.1.2.8 — the TBS tail is optional issuerUniqueID [1],
    // subjectUniqueID [2], extensions [3], in that order and at most once.
    // Anything else (or a duplicate/out-of-order field) is rejected.
    var extensions_elem: ?der.Element = null;
    {
        var tail_pos = pub_key_info.slice.end;
        var last_tag: u8 = 0;
        while (tail_pos < tbs_certificate.slice.end) {
            const field = try parseBounded(cert_bytes, tail_pos, tbs_certificate.slice.end);
            if (field.identifier.class != .context_specific)
                return error.CertificateFieldHasWrongDataType;
            const tag: u8 = @backingInt(field.identifier.tag);
            if (tag < 1 or tag > 3 or tag <= last_tag)
                return error.CertificateFieldHasWrongDataType;
            switch (tag) {
                1, 2 => {
                    if (field.identifier.pc != .primitive)
                        return error.CertificateFieldHasWrongDataType;
                    if (field.slice.end == field.slice.start)
                        return error.CertificateHasInvalidBitString;
                    if (cert_bytes[field.slice.start] > 7)
                        return error.CertificateHasInvalidBitString;
                },
                3 => {
                    if (field.identifier.pc != .constructed)
                        return error.CertificateFieldHasWrongDataType;
                    extensions_elem = field;
                },
                else => unreachable,
            }
            last_tag = tag;
            tail_pos = field.slice.end;
        }
    }

    // Extensions
    var subject_alt_name_slice = der.Element.Slice.empty;
    var key_usage_slice = der.Element.Slice.empty;
    var ext_key_usage_slice = der.Element.Slice.empty;
    var name_constraints_slice = der.Element.Slice.empty;
    var name_constraints_critical = false;
    var is_ca = false;
    var basic_constraints_path_len: ?u8 = null;
    if (extensions_elem) |outer_extensions| {
        const extensions = try parseBounded(
            cert_bytes,
            outer_extensions.slice.start,
            outer_extensions.slice.end,
        );
        try requireCertificateSequence(extensions);
        if (extensions.slice.end != outer_extensions.slice.end)
            return error.CertificateFieldHasInvalidLength;

        // Only processed extensions can overwrite parsed policy state. Recognition
        // is semantic for these five: obsolete X.509v1 and modern PKIX OID forms
        // map to the same ID and intentionally count as duplicates.
        var seen_extensions: std.EnumSet(ExtensionId) = .empty;
        var ext_i = extensions.slice.start;
        while (ext_i < extensions.slice.end) {
            const extension = try parseBounded(cert_bytes, ext_i, extensions.slice.end);
            try requireCertificateSequence(extension);
            ext_i = extension.slice.end;
            const oid_elem = try parseBounded(
                cert_bytes,
                extension.slice.start,
                extension.slice.end,
            );
            const critical_elem = try parseBounded(
                cert_bytes,
                oid_elem.slice.end,
                extension.slice.end,
            );
            const extension_critical = critical_elem.identifier.tag == .boolean;
            if (extension_critical and critical_elem.slice.end - critical_elem.slice.start != 1)
                return error.CertificateFieldHasWrongDataType;
            const is_critical = extension_critical and cert_bytes[critical_elem.slice.start] != 0;
            const ext_id = parseExtensionId(cert_bytes, oid_elem) catch |err| switch (err) {
                error.CertificateHasUnrecognizedObjectId => {
                    if (is_critical) return error.CertificateUnsupportedCriticalExtension;
                    continue;
                },
                else => |e| return e,
            };
            switch (ext_id) {
                .subject_alt_name,
                .key_usage,
                .ext_key_usage,
                .basic_constraints,
                .name_constraints,
                => {
                    if (seen_extensions.contains(ext_id)) return error.CertificateHasDuplicateExtension;
                    seen_extensions.insert(ext_id);
                },
                else => {},
            }
            const ext_bytes_elem = if (!extension_critical)
                critical_elem
            else
                try parseBounded(cert_bytes, critical_elem.slice.end, extension.slice.end);
            if (ext_bytes_elem.slice.end != extension.slice.end)
                return error.CertificateFieldHasInvalidLength;
            switch (ext_id) {
                .subject_alt_name => {
                    // RFC 5280 §4.2.1.6 — SubjectAltName is a GeneralNames
                    // SEQUENCE. Validate the outer wrapper here so callers
                    // without hostname verification (such as mTLS client auth)
                    // cannot silently accept a malformed SAN extension.
                    const san_bytes = cert_bytes[ext_bytes_elem.slice.start..ext_bytes_elem.slice.end];
                    const general_names = try der.Element.parse(san_bytes, 0);
                    if (general_names.identifier.class != .universal or
                        general_names.identifier.tag != .sequence or
                        general_names.identifier.pc != .constructed or
                        general_names.slice.end != san_bytes.len)
                    {
                        return error.CertificateFieldHasWrongDataType;
                    }
                    subject_alt_name_slice = ext_bytes_elem.slice;
                },
                .key_usage => key_usage_slice = ext_bytes_elem.slice,
                .ext_key_usage => ext_key_usage_slice = ext_bytes_elem.slice,
                .basic_constraints => {
                    const basic_constraints = try parseBasicConstraints(
                        cert_bytes,
                        ext_bytes_elem.slice,
                    );
                    is_ca = basic_constraints.is_ca;
                    basic_constraints_path_len = basic_constraints.path_len;
                },
                .name_constraints => {
                    name_constraints_slice = ext_bytes_elem.slice;
                    name_constraints_critical = is_critical;
                },
                else => {
                    // RFC 5280 §4.2: OID recognition does not process an extension.
                    if (is_critical) return error.CertificateUnsupportedCriticalExtension;
                },
            }
        }
    }

    var parsed: Parsed = .init(
        cert,
        issuer.slice,
        subject.slice,
        common_name,
        signature,
        signature_algorithm,
        pub_key_algo,
        pub_key,
        .{ .start = certificate.slice.start, .end = tbs_certificate.slice.end },
        subject_alt_name_slice,
        key_usage_slice,
        ext_key_usage_slice,
        name_constraints_slice,
        name_constraints_critical,
        .{
            .not_before = not_before_utc,
            .not_after = not_after_utc,
        },
        version,
    );
    parsed.is_ca = is_ca;
    parsed.basic_constraints_path_len = basic_constraints_path_len;
    return parsed;
}

const BasicConstraints = struct {
    is_ca: bool = false,
    path_len: ?u8 = null,
};

fn parseBasicConstraints(
    bytes: []const u8,
    extension_slice: der.Element.Slice,
) ParseError!BasicConstraints {
    const sequence = try der.Element.parse(bytes, extension_slice.start);
    if (sequence.identifier.tag != .sequence) return error.CertificateFieldHasWrongDataType;
    if (sequence.slice.end != extension_slice.end) return error.CertificateFieldHasInvalidLength;

    var result: BasicConstraints = .{};
    var field_index = sequence.slice.start;
    if (field_index < sequence.slice.end) {
        const ca = try der.Element.parse(bytes, field_index);
        if (ca.identifier.tag == .boolean) {
            if (ca.slice.end - ca.slice.start != 1) return error.CertificateFieldHasInvalidLength;
            result.is_ca = bytes[ca.slice.start] != 0;
            field_index = ca.slice.end;
        }
    }
    if (field_index < sequence.slice.end) {
        const path_len = try der.Element.parse(bytes, field_index);
        if (path_len.identifier.tag != .integer) return error.CertificateFieldHasWrongDataType;
        const encoded = bytes[path_len.slice.start..path_len.slice.end];
        if (encoded.len == 0 or encoded.len > 2) return error.CertificateFieldHasInvalidLength;
        if (encoded[0] & 0x80 != 0) return error.CertificateFieldHasWrongDataType;
        var value: u16 = 0;
        for (encoded) |byte| value = (value << 8) | byte;
        if (value > std.math.maxInt(u8)) return error.CertificateFieldHasInvalidLength;
        result.path_len = @intCast(value);
        field_index = path_len.slice.end;
    }
    if (field_index != sequence.slice.end) return error.CertificateFieldHasInvalidLength;
    if (result.path_len != null and result.is_ca == false) return error.CertificateFieldHasInvalidLength;
    return result;
}

// RFC 5280 §4.2.1.9 — pathLenConstraint requires cA to be asserted.
test "parseBasicConstraints rejects pathLenConstraint without cA" {
    const encoded = "\x30\x03\x02\x01\x00";
    const extension_slice: der.Element.Slice = .{ .start = 0, .end = encoded.len };

    try testing.expectError(
        error.CertificateFieldHasInvalidLength,
        parseBasicConstraints(encoded, extension_slice),
    );
}

// RFC 5280 §4.2 — an unrecognized critical extension must cause rejection.
test "parse rejects unknown critical extension" {
    const cert_der = &[_]u8{
        0x30, 0x81, 0x80, 0x30, 0x6b, 0xa0, 0x03, 0x02, 0x01, 0x02, 0x02, 0x01,
        0x01, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01,
        0x01, 0x0b, 0x05, 0x00, 0x30, 0x00, 0x30, 0x22, 0x18, 0x0f, 0x32, 0x30,
        0x32, 0x36, 0x30, 0x31, 0x30, 0x31, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30,
        0x5a, 0x18, 0x0f, 0x32, 0x30, 0x33, 0x30, 0x30, 0x31, 0x30, 0x31, 0x30,
        0x30, 0x30, 0x30, 0x30, 0x30, 0x5a, 0x30, 0x00, 0x30, 0x1a, 0x30, 0x0d,
        0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05,
        0x00, 0x03, 0x09, 0x00, 0x30, 0x06, 0x02, 0x01, 0x01, 0x02, 0x01, 0x03,
        0xa3, 0x0e, 0x30, 0x0c, 0x30, 0x0a, 0x06, 0x03, 0x2a, 0x03, 0x04, 0x01,
        0x01, 0xff, 0x04, 0x00, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86,
        0xf7, 0x0d, 0x01, 0x01, 0x0b, 0x05, 0x00, 0x03, 0x02, 0x00, 0x00,
    };
    const cert: Certificate = .{ .buffer = cert_der, .index = 0 };

    try testing.expectError(error.CertificateUnsupportedCriticalExtension, cert.parse());
}

// RFC 5280 §4.2 — a certificate must not contain duplicate extension OIDs.
test "parse rejects duplicate recognized extensions" {
    const cert_der = &[_]u8{
        0x30, 0x81, 0x8a, 0x30, 0x75, 0xa0, 0x03, 0x02, 0x01, 0x02, 0x02, 0x01,
        0x01, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01,
        0x01, 0x0b, 0x05, 0x00, 0x30, 0x00, 0x30, 0x22, 0x18, 0x0f, 0x32, 0x30,
        0x32, 0x36, 0x30, 0x31, 0x30, 0x31, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30,
        0x5a, 0x18, 0x0f, 0x32, 0x30, 0x33, 0x30, 0x30, 0x31, 0x30, 0x31, 0x30,
        0x30, 0x30, 0x30, 0x30, 0x30, 0x5a, 0x30, 0x00, 0x30, 0x1a, 0x30, 0x0d,
        0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05,
        0x00, 0x03, 0x09, 0x00, 0x30, 0x06, 0x02, 0x01, 0x01, 0x02, 0x01, 0x03,
        0xa3, 0x18, 0x30, 0x16, 0x30, 0x09, 0x06, 0x03, 0x55, 0x1d, 0x11, 0x04,
        0x02, 0x30, 0x00, 0x30, 0x09, 0x06, 0x03, 0x55, 0x1d, 0x11, 0x04, 0x02,
        0x30, 0x00, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d,
        0x01, 0x01, 0x0b, 0x05, 0x00, 0x03, 0x02, 0x00, 0x00,
    };
    const cert: Certificate = .{ .buffer = cert_der, .index = 0 };

    try testing.expectError(error.CertificateHasDuplicateExtension, cert.parse());
}

// RFC 5280 §4.2 — recognized extensions outside tls's processing set do not
// overwrite parsed policy state, including obsolete and modern OID aliases.
test "parse accepts old and new authority key identifier OIDs" {
    const cert_der = &[_]u8{
        0x30, 0x81, 0x8a, 0x30, 0x75, 0xa0, 0x03, 0x02, 0x01, 0x02, 0x02, 0x01,
        0x01, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01,
        0x01, 0x0b, 0x05, 0x00, 0x30, 0x00, 0x30, 0x22, 0x18, 0x0f, 0x32, 0x30,
        0x32, 0x36, 0x30, 0x31, 0x30, 0x31, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30,
        0x5a, 0x18, 0x0f, 0x32, 0x30, 0x33, 0x30, 0x30, 0x31, 0x30, 0x31, 0x30,
        0x30, 0x30, 0x30, 0x30, 0x30, 0x5a, 0x30, 0x00, 0x30, 0x1a, 0x30, 0x0d,
        0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05,
        0x00, 0x03, 0x09, 0x00, 0x30, 0x06, 0x02, 0x01, 0x01, 0x02, 0x01, 0x03,
        0xa3, 0x18, 0x30, 0x16, 0x30, 0x09, 0x06, 0x03, 0x55, 0x1d, 0x01, 0x04,
        0x02, 0x30, 0x00, 0x30, 0x09, 0x06, 0x03, 0x55, 0x1d, 0x23, 0x04, 0x02,
        0x30, 0x00, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d,
        0x01, 0x01, 0x0b, 0x05, 0x00, 0x03, 0x02, 0x00, 0x00,
    };
    const cert: Certificate = .{ .buffer = cert_der, .index = 0 };

    _ = try cert.parse();
}

fn contents(cert: Certificate, elem: der.Element) []const u8 {
    return cert.buffer[elem.slice.start..elem.slice.end];
}

const ParseBitStringError = error{
    CertificateFieldHasWrongDataType,
    CertificateHasInvalidBitString,
};

fn parseBitString(cert: Certificate, elem: der.Element) !der.Element.Slice {
    if (elem.identifier.tag != .bitstring) return error.CertificateFieldHasWrongDataType;
    if (elem.slice.end - elem.slice.start < 1) return error.CertificateHasInvalidBitString;
    if (cert.buffer[elem.slice.start] != 0) return error.CertificateHasInvalidBitString;
    return .{ .start = elem.slice.start + 1, .end = elem.slice.end };
}

// ITU-T X.690 §8.6.2.2 — DER BIT STRING content starts with an unused-bits octet.
test "parseBitString rejects empty bit string content" {
    const cert: Certificate = .{ .buffer = "\x03\x00", .index = 0 };
    const elem = try der.Element.parse(cert.buffer, 0);

    try testing.expectError(error.CertificateHasInvalidBitString, parseBitString(cert, elem));
}

const ParseTimeError = error{ CertificateTimeInvalid, CertificateFieldHasWrongDataType };

/// Returns number of seconds since epoch.
fn parseTime(cert: Certificate, elem: der.Element) ParseTimeError!u64 {
    const bytes = cert.contents(elem);
    switch (elem.identifier.tag) {
        .utc_time => {
            // Example: "YYMMDD000000Z"
            if (bytes.len != 13)
                return error.CertificateTimeInvalid;
            if (bytes[12] != 'Z')
                return error.CertificateTimeInvalid;

            const year_two_digits = try parseTimeDigits(bytes[0..2], 0, 99);
            const year: u16 = if (year_two_digits >= 50)
                @as(u16, 1900) + year_two_digits
            else
                @as(u16, 2000) + year_two_digits;
            return dateToSeconds(.{
                .year = year,
                .month = try parseTimeDigits(bytes[2..4], 1, 12),
                .day = try parseTimeDigits(bytes[4..6], 1, 31),
                .hour = try parseTimeDigits(bytes[6..8], 0, 23),
                .minute = try parseTimeDigits(bytes[8..10], 0, 59),
                .second = try parseTimeDigits(bytes[10..12], 0, 59),
            });
        },
        .generalized_time => {
            // Example: "19920521000000Z"
            if (bytes.len != 15)
                return error.CertificateTimeInvalid;
            if (bytes[14] != 'Z')
                return error.CertificateTimeInvalid;
            return dateToSeconds(.{
                .year = try parseYear4(bytes[0..4]),
                .month = try parseTimeDigits(bytes[4..6], 1, 12),
                .day = try parseTimeDigits(bytes[6..8], 1, 31),
                .hour = try parseTimeDigits(bytes[8..10], 0, 23),
                .minute = try parseTimeDigits(bytes[10..12], 0, 59),
                .second = try parseTimeDigits(bytes[12..14], 0, 59),
            });
        },
        else => return error.CertificateFieldHasWrongDataType,
    }
}

// RFC 5280 §4.1.2.5.1 — UTCTime years 50 through 99 denote 1950 through 1999,
// while years 00 through 49 denote 2000 through 2049.
test "parseTime maps UTCTime centuries and expires 1999 certificates" {
    const expired_cert: Certificate = .{ .buffer = "\x17\x0d991231235959Z", .index = 0 };
    const expired_elem = try der.Element.parse(expired_cert.buffer, 0);
    const not_after = try parseTime(expired_cert, expired_elem);
    var parsed = parsedForNameConstraintsTest("", .empty, .empty, .empty, false);
    parsed.validity = .{ .not_before = 0, .not_after = not_after };

    const now_sec: i64 = @intCast(Date.toSeconds(.{
        .year = 2020,
        .month = 1,
        .day = 1,
        .hour = 0,
        .minute = 0,
        .second = 0,
    }));
    try testing.expectError(error.CertificateExpired, parsed.verify(parsed, now_sec));

    const future_cert: Certificate = .{ .buffer = "\x17\x0d490101000000Z", .index = 0 };
    const future_elem = try der.Element.parse(future_cert.buffer, 0);
    try testing.expectEqual(
        Date.toSeconds(.{
            .year = 2049,
            .month = 1,
            .day = 1,
            .hour = 0,
            .minute = 0,
            .second = 0,
        }),
        try parseTime(future_cert, future_elem),
    );
}

// RFC 5280 §4.1.2.5.2 — GeneralizedTime is exactly YYYYMMDDHHMMSSZ: seconds
// are present, the timezone is Z, and fractional seconds are forbidden.
test "parseTime enforces GeneralizedTime certificate grammar" {
    const valid: Certificate = .{ .buffer = "\x18\x0f20240101000000Z", .index = 0 };
    const valid_elem = try der.Element.parse(valid.buffer, 0);
    _ = try parseTime(valid, valid_elem);

    const missing_z: Certificate = .{ .buffer = "\x18\x0f202401010000000", .index = 0 };
    const missing_z_elem = try der.Element.parse(missing_z.buffer, 0);
    try testing.expectError(error.CertificateTimeInvalid, parseTime(missing_z, missing_z_elem));

    const fractional: Certificate = .{ .buffer = "\x18\x1120240101000000.3Z", .index = 0 };
    const fractional_elem = try der.Element.parse(fractional.buffer, 0);
    try testing.expectError(error.CertificateTimeInvalid, parseTime(fractional, fractional_elem));
}

// RFC 5280 §4.1.2.5.1 and §4.1.2.5.2 — certificate times must identify a
// real calendar date, including Gregorian leap-year handling for February.
test "parseTime rejects impossible dates and accepts leap day" {
    const february_31: Certificate = .{ .buffer = "\x17\x0d240231000000Z", .index = 0 };
    const february_31_elem = try der.Element.parse(february_31.buffer, 0);
    try testing.expectError(error.CertificateTimeInvalid, parseTime(february_31, february_31_elem));

    const leap_day: Certificate = .{ .buffer = "\x18\x0f20240229000000Z", .index = 0 };
    const leap_day_elem = try der.Element.parse(leap_day.buffer, 0);
    _ = try parseTime(leap_day, leap_day_elem);

    const non_leap_day: Certificate = .{ .buffer = "\x18\x0f20230229000000Z", .index = 0 };
    const non_leap_day_elem = try der.Element.parse(non_leap_day.buffer, 0);
    try testing.expectError(
        error.CertificateTimeInvalid,
        parseTime(non_leap_day, non_leap_day_elem),
    );
}

fn dateToSeconds(date: Date) ParseTimeError!u64 {
    const days_in_month = [12]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    var day_max = days_in_month[date.month - 1];
    if (date.month == 2 and isLeapYear(date.year)) day_max = 29;
    if (date.day > day_max) return error.CertificateTimeInvalid;
    return date.toSeconds();
}

fn isLeapYear(year: u16) bool {
    return year % 400 == 0 or (year % 4 == 0 and year % 100 != 0);
}

const Date = struct {
    /// example: 1999
    year: u16,
    /// range: 1 to 12
    month: u8,
    /// range: 1 to 31
    day: u8,
    /// range: 0 to 59
    hour: u8,
    /// range: 0 to 59
    minute: u8,
    /// range: 0 to 59
    second: u8,

    /// Convert to number of seconds since epoch.
    pub fn toSeconds(date: Date) u64 {
        var sec: u64 = 0;

        {
            var year: u16 = 1970;
            while (year < date.year) : (year += 1) {
                const days: u64 = std.time.epoch.getDaysInYear(year);
                sec += days * std.time.epoch.secs_per_day;
            }
        }

        {
            var month: u4 = 1;
            while (month < date.month) : (month += 1) {
                const days: u64 = std.time.epoch.getDaysInMonth(
                    date.year,
                    @fromBackingInt(month),
                );
                sec += days * std.time.epoch.secs_per_day;
            }
        }

        sec += (date.day - 1) * @as(u64, std.time.epoch.secs_per_day);
        sec += date.hour * @as(u64, 60 * 60);
        sec += date.minute * @as(u64, 60);
        sec += date.second;

        return sec;
    }
};

fn parseTimeDigits(text: *const [2]u8, min: u8, max: u8) !u8 {
    const nn: @Vector(2, u16) = .{ text[0], text[1] };
    const zero: @Vector(2, u16) = .{ '0', '0' };
    const mm: @Vector(2, u16) = .{ 10, 1 };
    const result = @reduce(.Add, (nn -% zero) *% mm);
    if (result < min) return error.CertificateTimeInvalid;
    if (result > max) return error.CertificateTimeInvalid;
    return @intCast(result);
}

test parseTimeDigits {
    const expectEqual = testing.expectEqual;
    try expectEqual(@as(u8, 0), try parseTimeDigits("00", 0, 99));
    try expectEqual(@as(u8, 99), try parseTimeDigits("99", 0, 99));
    try expectEqual(@as(u8, 42), try parseTimeDigits("42", 0, 99));

    const expectError = testing.expectError;
    try expectError(error.CertificateTimeInvalid, parseTimeDigits("13", 1, 12));
    try expectError(error.CertificateTimeInvalid, parseTimeDigits("00", 1, 12));
    try expectError(error.CertificateTimeInvalid, parseTimeDigits("Di", 0, 99));
}

fn parseYear4(text: *const [4]u8) !u16 {
    const nnnn: @Vector(4, u32) = .{ text[0], text[1], text[2], text[3] };
    const zero: @Vector(4, u32) = .{ '0', '0', '0', '0' };
    const mmmm: @Vector(4, u32) = .{ 1000, 100, 10, 1 };
    const result = @reduce(.Add, (nnnn -% zero) *% mmmm);
    if (result > 9999) return error.CertificateTimeInvalid;
    return @intCast(result);
}

test parseYear4 {
    const expectEqual = testing.expectEqual;
    try expectEqual(@as(u16, 0), try parseYear4("0000"));
    try expectEqual(@as(u16, 9999), try parseYear4("9999"));
    try expectEqual(@as(u16, 1988), try parseYear4("1988"));

    const expectError = testing.expectError;
    try expectError(error.CertificateTimeInvalid, parseYear4("999b"));
    try expectError(error.CertificateTimeInvalid, parseYear4("crap"));
    try expectError(error.CertificateTimeInvalid, parseYear4("r:bQ"));
}

const rsassa_pss_oid = [_]u8{ 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0A };
const mgf1_oid = [_]u8{ 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x08 };
const sha256_oid = [_]u8{ 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01 };
const sha384_oid = [_]u8{ 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x02 };
const sha512_oid = [_]u8{ 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x03 };

pub const PssHash = enum {
    sha256,
    sha384,
    sha512,

    pub fn digestLen(self: PssHash) u32 {
        return switch (self) {
            .sha256 => 32,
            .sha384 => 48,
            .sha512 => 64,
        };
    }

    pub fn algorithm(self: PssHash) Algorithm {
        return switch (self) {
            .sha256 => .rsassaPss_with_SHA256,
            .sha384 => .rsassaPss_with_SHA384,
            .sha512 => .rsassaPss_with_SHA512,
        };
    }

    fn fromHash(comptime Hash: type) ?PssHash {
        return switch (Hash) {
            crypto.hash.sha2.Sha256 => .sha256,
            crypto.hash.sha2.Sha384 => .sha384,
            crypto.hash.sha2.Sha512 => .sha512,
            else => null,
        };
    }
};

/// RSASSA-PSS-params from an AlgorithmIdentifier (RFC 4055 §3.1, §4.1).
/// The parser retains every field so key and signature constraints cannot be
/// discarded before verification.
pub const PssParameters = struct {
    hash: PssHash,
    mgf1_hash: PssHash,
    salt_length: u32,
    trailer_field: u32,

    /// The parameters a TLS 1.3 RSA-PSS scheme carries implicitly. Unlike a
    /// certificate AlgorithmIdentifier, CertificateVerify has no DER to parse.
    pub fn forTls(comptime Hash: type) PssParameters {
        const hash = comptime PssHash.fromHash(Hash) orelse
            @compileError("TLS RSA-PSS requires SHA-256, SHA-384, or SHA-512");
        return .{
            .hash = hash,
            .mgf1_hash = hash,
            .salt_length = hash.digestLen(),
            .trailer_field = 1,
        };
    }

    /// TLS 1.3 RSA-PSS uses MGF1 with the scheme hash, salt length equal to
    /// the digest length, and trailerField 1 (RFC 8446 §4.2.3).
    pub fn matchesTls(self: PssParameters, comptime Hash: type) bool {
        const hash = PssHash.fromHash(Hash) orelse return false;
        return self.hash == hash and
            self.mgf1_hash == hash and
            self.salt_length == hash.digestLen() and
            self.trailer_field == 1;
    }

    fn matchesSignature(self: PssParameters) bool {
        return self.mgf1_hash == self.hash and
            self.salt_length == self.hash.digestLen() and
            self.trailer_field == 1;
    }
};

fn parseSignatureAlgorithmIdentifier(
    bytes: []const u8,
    sig_algo: der.Element,
) ParseError!Algorithm {
    if (sig_algo.identifier.class != .universal or
        sig_algo.identifier.tag != .sequence or
        sig_algo.identifier.pc != .constructed)
        return error.CertificateFieldHasWrongDataType;
    const algo_elem = try der.Element.parse(bytes, sig_algo.slice.start);
    if (algo_elem.slice.end > sig_algo.slice.end) return error.CertificateFieldHasInvalidLength;
    if (algo_elem.identifier.tag != .object_identifier)
        return error.CertificateFieldHasWrongDataType;
    const oid_bytes = bytes[algo_elem.slice.start..algo_elem.slice.end];
    if (Algorithm.map.get(oid_bytes)) |alg| {
        if (algo_elem.slice.end > sig_algo.slice.end)
            return error.CertificateFieldHasInvalidLength;
        switch (alg) {
            // RFC 9881 §2 and RFC 8410 §4 — ML-DSA and Ed25519
            // AlgorithmIdentifier parameters MUST be absent.
            .ml_dsa_44, .ml_dsa_65, .ml_dsa_87, .curveEd25519 => {
                if (algo_elem.slice.end != sig_algo.slice.end)
                    return error.CertificateFieldHasWrongDataType;
            },
            // RFC 3279 / RFC 5480 — the classic RSA and ECDSA signature
            // algorithms admit no parameter beyond an optional NULL.
            else => {
                if (algo_elem.slice.end != sig_algo.slice.end) {
                    const params = try der.Element.parse(bytes, algo_elem.slice.end);
                    if (params.slice.end != sig_algo.slice.end)
                        return error.CertificateFieldHasInvalidLength;
                    if (params.identifier.class != .universal or
                        params.identifier.tag != .null or
                        params.identifier.pc != .primitive or
                        params.slice.start != params.slice.end)
                        return error.CertificateFieldHasWrongDataType;
                }
            },
        }
        return alg;
    }
    if (mem.eql(u8, oid_bytes, &rsassa_pss_oid))
        return parseRsaPssSignatureAlgorithm(bytes, algo_elem.slice.end, sig_algo.slice.end);
    return error.CertificateHasUnrecognizedObjectId;
}

/// RFC 4055 §3.1 — parse RSASSA-PSS-params for a certificate signature or
/// SubjectPublicKeyInfo. The caller applies the usage-specific constraints.
fn parseRsaPssParameters(
    bytes: []const u8,
    params_start: u32,
    params_end: u32,
) ParseError!PssParameters {
    if (params_start >= params_end) return error.CertificateHasUnrecognizedObjectId;
    const params = try der.Element.parse(bytes, params_start);
    if (params.slice.end != params_end) return error.CertificateFieldHasInvalidLength;
    if (params.identifier.class != .universal or
        params.identifier.tag != .sequence or
        params.identifier.pc != .constructed)
        return error.CertificateFieldHasWrongDataType;

    var pos = params.slice.start;
    var last_tag: ?u8 = null;
    var hash_alg: ?PssHash = null;
    var mgf_hash: ?PssHash = null;
    var salt_len: ?u32 = null;
    var trailer_field: u32 = 1;

    while (pos < params.slice.end) {
        const field = try der.Element.parse(bytes, pos);
        if (field.slice.end > params.slice.end) return error.CertificateFieldHasInvalidLength;
        pos = field.slice.end;
        if (field.identifier.class != .context_specific or field.identifier.pc != .constructed)
            return error.CertificateFieldHasWrongDataType;
        const tag: u8 = @backingInt(field.identifier.tag);
        if (last_tag) |prev| {
            if (tag <= prev) return error.CertificateFieldHasWrongDataType;
        }
        last_tag = tag;
        switch (tag) {
            0 => hash_alg = try parsePssHashAlgorithm(bytes, field.slice.start, field.slice.end),
            1 => mgf_hash = try parsePssMaskGenAlgorithm(bytes, field.slice.start, field.slice.end),
            2 => salt_len = try parseSmallNonNegativeInt(bytes, field.slice.start, field.slice.end),
            3 => trailer_field = try parseSmallNonNegativeInt(
                bytes,
                field.slice.start,
                field.slice.end,
            ),
            else => return error.CertificateFieldHasWrongDataType,
        }
    }

    return .{
        .hash = hash_alg orelse return error.CertificateHasUnrecognizedObjectId,
        .mgf1_hash = mgf_hash orelse return error.CertificateHasUnrecognizedObjectId,
        .salt_length = salt_len orelse 20,
        .trailer_field = trailer_field,
    };
}

/// RFC 4055 §3.1, RFC 8446 §4.2.3 — certificate signatures use the TLS PSS
/// constraints. SubjectPublicKeyInfo parsing below reuses the same field parser.
fn parseRsaPssSignatureAlgorithm(
    bytes: []const u8,
    params_start: u32,
    sig_algo_end: u32,
) ParseError!Algorithm {
    const params = try parseRsaPssParameters(bytes, params_start, sig_algo_end);
    if (!params.matchesSignature()) return error.CertificateHasUnrecognizedObjectId;
    return params.hash.algorithm();
}

/// RFC 4055 §2.1 — rsaEncryption parameters are exactly NULL.
fn parseRsaEncryptionParameters(
    bytes: []const u8,
    params_start: u32,
    params_end: u32,
) ParseError!void {
    if (params_start >= params_end) return error.CertificateFieldHasWrongDataType;
    const params = try der.Element.parse(bytes, params_start);
    if (params.slice.end != params_end) return error.CertificateFieldHasInvalidLength;
    if (params.identifier.class != .universal or
        params.identifier.tag != .null or
        params.identifier.pc != .primitive or
        params.slice.start != params.slice.end)
        return error.CertificateFieldHasWrongDataType;
}

// RFC 4055 §2.1 — rsaEncryption AlgorithmIdentifier parameters are exactly
// NULL, not absent, a different type, or a valid NULL followed by more data.
// RFC 9881 §2 — an ML-DSA AlgorithmIdentifier carries no parameters. A NULL
// after the OID is a different encoding of the same algorithm and is rejected
// before a verifier ever sees it.
test "ML-DSA signature AlgorithmIdentifier rejects parameters" {
    const params_present = [_]u8{
        0x30, 0x0d, // SEQUENCE, 13 content bytes
        0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x03, 0x12, // id-ML-DSA-65
        0x05, 0x00, // NULL
    };
    const element = try der.Element.parse(&params_present, 0);
    try testing.expectError(
        error.CertificateFieldHasWrongDataType,
        parseSignatureAlgorithmIdentifier(&params_present, element),
    );

    const params_absent = [_]u8{
        0x30, 0x0b, // SEQUENCE, 11 content bytes
        0x06, 0x09,
        0x60, 0x86,
        0x48, 0x01,
        0x65, 0x03,
        0x04, 0x03,
        0x12,
    };
    const absent_element = try der.Element.parse(&params_absent, 0);
    try testing.expectEqual(
        Algorithm.ml_dsa_65,
        try parseSignatureAlgorithmIdentifier(&params_absent, absent_element),
    );
}

test "rsaEncryption SubjectPublicKeyInfo parameters require exactly NULL" {
    try parseRsaEncryptionParameters("\x05\x00", 0, 2);
    try testing.expectError(
        error.CertificateFieldHasWrongDataType,
        parseRsaEncryptionParameters("", 0, 0),
    );
    try testing.expectError(
        error.CertificateFieldHasWrongDataType,
        parseRsaEncryptionParameters("\x30\x00", 0, 2),
    );
    try testing.expectError(
        error.CertificateFieldHasInvalidLength,
        parseRsaEncryptionParameters("\x05\x00\x00", 0, 3),
    );
}

fn parsePssHashAlgorithm(bytes: []const u8, start: u32, end: u32) ParseError!PssHash {
    if (start >= end) return error.CertificateFieldHasInvalidLength;
    const seq = try der.Element.parse(bytes, start);
    if (seq.slice.end != end) return error.CertificateFieldHasInvalidLength;
    if (seq.identifier.class != .universal or
        seq.identifier.tag != .sequence or
        seq.identifier.pc != .constructed)
        return error.CertificateFieldHasWrongDataType;
    const oid = try der.Element.parse(bytes, seq.slice.start);
    if (oid.slice.end > seq.slice.end) return error.CertificateFieldHasInvalidLength;
    if (oid.identifier.tag != .object_identifier)
        return error.CertificateFieldHasWrongDataType;
    if (oid.slice.end < seq.slice.end) {
        const null_elem = try der.Element.parse(bytes, oid.slice.end);
        if (null_elem.slice.end != seq.slice.end) return error.CertificateFieldHasInvalidLength;
        if (null_elem.identifier.tag != .null or null_elem.slice.start != null_elem.slice.end)
            return error.CertificateFieldHasWrongDataType;
    }
    const oid_bytes = bytes[oid.slice.start..oid.slice.end];
    if (mem.eql(u8, oid_bytes, &sha256_oid)) return .sha256;
    if (mem.eql(u8, oid_bytes, &sha384_oid)) return .sha384;
    if (mem.eql(u8, oid_bytes, &sha512_oid)) return .sha512;
    return error.CertificateHasUnrecognizedObjectId;
}

fn parsePssMaskGenAlgorithm(bytes: []const u8, start: u32, end: u32) ParseError!PssHash {
    if (start >= end) return error.CertificateFieldHasInvalidLength;
    const seq = try der.Element.parse(bytes, start);
    if (seq.slice.end != end) return error.CertificateFieldHasInvalidLength;
    if (seq.identifier.class != .universal or
        seq.identifier.tag != .sequence or
        seq.identifier.pc != .constructed)
        return error.CertificateFieldHasWrongDataType;
    const oid = try der.Element.parse(bytes, seq.slice.start);
    if (oid.slice.end > seq.slice.end) return error.CertificateFieldHasInvalidLength;
    if (oid.identifier.tag != .object_identifier)
        return error.CertificateFieldHasWrongDataType;
    if (!mem.eql(u8, bytes[oid.slice.start..oid.slice.end], &mgf1_oid))
        return error.CertificateHasUnrecognizedObjectId;
    return parsePssHashAlgorithm(bytes, oid.slice.end, seq.slice.end);
}

fn parseSmallNonNegativeInt(bytes: []const u8, start: u32, end: u32) ParseError!u32 {
    if (start >= end) return error.CertificateFieldHasInvalidLength;
    const elem = try der.Element.parse(bytes, start);
    if (elem.slice.end != end) return error.CertificateFieldHasInvalidLength;
    if (elem.identifier.class != .universal or
        elem.identifier.tag != .integer or
        elem.identifier.pc != .primitive)
        return error.CertificateFieldHasWrongDataType;
    const raw = bytes[elem.slice.start..elem.slice.end];
    if (raw.len == 0 or raw[0] & 0x80 != 0 or raw.len > 4)
        return error.CertificateFieldHasInvalidLength;
    // X.690 §8.3.2 — a positive INTEGER needs a sign octet only when
    // the next octet has its high bit set. Any other leading zero is not DER.
    if (raw.len > 1 and raw[0] == 0 and raw[1] & 0x80 == 0)
        return error.CertificateFieldHasInvalidLength;
    var value: u32 = 0;
    for (raw) |b| value = (value << 8) | b;
    return value;
}

fn parseAlgorithmCategory(
    bytes: []const u8,
    element: der.Element,
) ParseEnumError!AlgorithmCategory {
    return parseEnum(AlgorithmCategory, bytes, element);
}

fn parseAttribute(bytes: []const u8, element: der.Element) ParseEnumError!Attribute {
    return parseEnum(Attribute, bytes, element);
}

fn parseNamedCurve(bytes: []const u8, element: der.Element) ParseEnumError!NamedCurve {
    return parseEnum(NamedCurve, bytes, element);
}

fn parseExtensionId(bytes: []const u8, element: der.Element) ParseEnumError!ExtensionId {
    return parseEnum(ExtensionId, bytes, element);
}

const ParseEnumError = error{
    CertificateFieldHasWrongDataType,
    CertificateHasUnrecognizedObjectId,
};

fn parseEnum(comptime E: type, bytes: []const u8, element: der.Element) ParseEnumError!E {
    if (element.identifier.tag != .object_identifier)
        return error.CertificateFieldHasWrongDataType;
    const oid_bytes = bytes[element.slice.start..element.slice.end];
    return E.map.get(oid_bytes) orelse return error.CertificateHasUnrecognizedObjectId;
}

const ParseVersionError = error{ UnsupportedCertificateVersion, CertificateFieldHasInvalidLength };

fn parseVersion(bytes: []const u8, version_elem: der.Element) ParseVersionError!Version {
    if (@as(u8, @bitCast(version_elem.identifier)) != 0xa0)
        return .v1;

    if (version_elem.slice.end - version_elem.slice.start != 3)
        return error.CertificateFieldHasInvalidLength;

    const encoded_version = bytes[version_elem.slice.start..version_elem.slice.end];

    if (mem.eql(u8, encoded_version, "\x02\x01\x02")) {
        return .v3;
    } else if (mem.eql(u8, encoded_version, "\x02\x01\x01")) {
        return .v2;
    } else if (mem.eql(u8, encoded_version, "\x02\x01\x00")) {
        return .v1;
    }

    return error.UnsupportedCertificateVersion;
}

fn verifyRsa(
    comptime Hash: type,
    msg: []const u8,
    sig: []const u8,
    pub_key_algo: Parsed.PubKeyAlgo,
    pub_key: []const u8,
) !void {
    if (pub_key_algo != .rsaEncryption) return error.CertificateSignatureAlgorithmMismatch;
    return rsa.PKCS1v1_5Signature.verifyDer(Hash, msg, sig, pub_key);
}

fn verifyRsaPss(
    comptime Hash: type,
    msg: []const u8,
    sig: []const u8,
    pub_key_algo: Parsed.PubKeyAlgo,
    pub_key: []const u8,
) !void {
    const params = switch (pub_key_algo) {
        .rsaEncryption => PssParameters.forTls(Hash),
        // RFC 8446 §4.2.3 assigns RSASSA-PSS OID keys to rsa_pss_pss_*.
        // Those schemes and RFC 4055 §3.3 parameter validation are not
        // implemented, so do not treat the issuer as an rsaEncryption key.
        .rsassa_pss => return error.CertificateSignatureAlgorithmUnsupported,
        else => return error.CertificateSignatureAlgorithmMismatch,
    };
    return rsa.PSSSignature.verifyDer(Hash, msg, sig, pub_key, 512, params);
}

fn verify_ecdsa(
    comptime Hash: type,
    message: []const u8,
    encoded_sig: []const u8,
    pub_key_algo: Parsed.PubKeyAlgo,
    sec1_pub_key: []const u8,
) Parsed.VerifyError!void {
    const sig_named_curve = switch (pub_key_algo) {
        .X9_62_id_ecPublicKey => |named_curve| named_curve,
        else => return error.CertificateSignatureAlgorithmMismatch,
    };

    switch (sig_named_curve) {
        .secp521r1 => {
            // P-521/SHA-512 has no std.crypto fallback. Uncompressed SEC1
            // points route through the backend handle path where the build
            // compiles fastp; compressed points and unsupported builds keep
            // the unsupported-curve verdict.
            if (comptime Hash == crypto.hash.sha2.Sha512) {
                if (comptime backend.supportsCurve(.p521) and
                    backend.supportsScheme(.ecdsa_p521_sha512))
                {
                    if (sec1_pub_key.len == backend.p521.public_key_len) {
                        const raw: *const [backend.p521.public_key_len]u8 = @ptrCast(sec1_pub_key.ptr);
                        var key = backend.p521.publicKeyFromRaw(raw) catch |err| switch (err) {
                            error.IdentityElement => return error.CertificateSignatureInvalid,
                            error.LibcryptoFailed => return error.LibcryptoFailed,
                        };
                        defer backend.p521.freeKey(&key);
                        backend.sign.verify(&key, .ecdsa_p521_sha512, message, encoded_sig) catch |err| switch (err) {
                            error.InvalidEncoding,
                            error.SignatureVerificationFailed,
                            => return error.CertificateSignatureInvalid,
                            error.LibcryptoFailed => return error.LibcryptoFailed,
                            else => unreachable,
                        };
                        return;
                    }
                }
            }
            return error.CertificateSignatureNamedCurveUnsupported;
        },
        // The two TLS ECDSA schemes route through the backend sign seam:
        // p256_nistz/fastp on native and EVP_DigestVerify on libcrypto. The
        // handle path takes an uncompressed SEC1 point; compressed points,
        // other hash pairings, and malformed key lengths stay on std.crypto.
        .X9_62_prime256v1 => {
            if (comptime Hash == crypto.hash.sha2.Sha256) {
                if (sec1_pub_key.len == backend.p256.public_key_len) {
                    const raw: *const [backend.p256.public_key_len]u8 = @ptrCast(sec1_pub_key.ptr);
                    var key = backend.p256.publicKeyFromRaw(raw) catch |err| switch (err) {
                        error.IdentityElement => return error.CertificateSignatureInvalid,
                        error.LibcryptoFailed => return error.LibcryptoFailed,
                    };
                    defer backend.p256.freeKey(&key);
                    backend.sign.verify(&key, .ecdsa_p256_sha256, message, encoded_sig) catch |err| switch (err) {
                        error.InvalidEncoding,
                        error.SignatureVerificationFailed,
                        => return error.CertificateSignatureInvalid,
                        error.LibcryptoFailed => return error.LibcryptoFailed,
                        else => unreachable,
                    };
                    return;
                }
            }
            return verify_ecdsa_std(.X9_62_prime256v1, Hash, message, encoded_sig, sec1_pub_key);
        },
        .secp384r1 => {
            if (comptime Hash == crypto.hash.sha2.Sha384) {
                if (sec1_pub_key.len == backend.p384.public_key_len) {
                    const raw: *const [backend.p384.public_key_len]u8 = @ptrCast(sec1_pub_key.ptr);
                    var key = backend.p384.publicKeyFromRaw(raw) catch |err| switch (err) {
                        error.IdentityElement => return error.CertificateSignatureInvalid,
                        error.LibcryptoFailed => return error.LibcryptoFailed,
                    };
                    defer backend.p384.freeKey(&key);
                    backend.sign.verify(&key, .ecdsa_p384_sha384, message, encoded_sig) catch |err| switch (err) {
                        error.InvalidEncoding,
                        error.SignatureVerificationFailed,
                        => return error.CertificateSignatureInvalid,
                        error.LibcryptoFailed => return error.LibcryptoFailed,
                        else => unreachable,
                    };
                    return;
                }
            }
            return verify_ecdsa_std(.secp384r1, Hash, message, encoded_sig, sec1_pub_key);
        },
    }
}

/// Strict RFC 3279 DER: SEQUENCE of two positive minimal INTEGERs bounded by
/// the curve's scalar length. std's `Signature.fromDer` accepts leading zero
/// padding and missing sign pads, so the std fallback must apply the same
/// canonicality rule as the backend verifier.
fn isCanonicalEcdsaDer(comptime scalar_length: usize, encoded: []const u8) bool {
    if (encoded.len < 8 or encoded.len > 127) return false;
    if (encoded[0] != 0x30 or encoded[1] != encoded.len - 2) return false;
    var i: usize = 2;
    for (0..2) |_| {
        if (i + 2 > encoded.len or encoded[i] != 0x02) return false;
        const len: usize = encoded[i + 1];
        i += 2;
        if (len == 0 or len > scalar_length + 1 or i + len > encoded.len) return false;
        const body = encoded[i..][0..len];
        if (body[0] & 0x80 != 0) return false;
        if (len > 1 and body[0] == 0 and body[1] & 0x80 == 0) return false;
        i += len;
    }
    return i == encoded.len;
}

fn verify_ecdsa_std(
    comptime curve: NamedCurve,
    comptime Hash: type,
    message: []const u8,
    encoded_sig: []const u8,
    sec1_pub_key: []const u8,
) Parsed.VerifyError!void {
    const scalar_length: usize = switch (curve) {
        .X9_62_prime256v1 => 32,
        .secp384r1 => 48,
        .secp521r1 => 66,
    };
    if (!isCanonicalEcdsaDer(scalar_length, encoded_sig))
        return error.CertificateSignatureInvalid;
    const Ecdsa = crypto.sign.ecdsa.Ecdsa(curve.Curve(), Hash);
    const sig = Ecdsa.Signature.fromDer(encoded_sig) catch |err| switch (err) {
        error.InvalidEncoding => return error.CertificateSignatureInvalid,
    };
    const pub_key = Ecdsa.PublicKey.fromSec1(sec1_pub_key) catch |err| switch (err) {
        error.InvalidEncoding => return error.CertificateSignatureInvalid,
        error.NonCanonical => return error.CertificateSignatureInvalid,
        error.NotSquare => return error.CertificateSignatureInvalid,
    };
    sig.verify(message, pub_key) catch |err| switch (err) {
        error.IdentityElement => return error.CertificateSignatureInvalid,
        error.NonCanonical => return error.CertificateSignatureInvalid,
        error.SignatureVerificationFailed => return error.CertificateSignatureInvalid,
    };
}

fn verifyEd25519(
    message: []const u8,
    encoded_sig: []const u8,
    pub_key_algo: Parsed.PubKeyAlgo,
    encoded_pub_key: []const u8,
) !void {
    if (pub_key_algo != .curveEd25519) return error.CertificateSignatureAlgorithmMismatch;
    const Ed25519 = crypto.sign.Ed25519;
    if (encoded_sig.len != Ed25519.Signature.encoded_length) return error.CertificateSignatureInvalid;
    const sig = Ed25519.Signature.fromBytes(encoded_sig[0..Ed25519.Signature.encoded_length].*);
    if (encoded_pub_key.len != Ed25519.PublicKey.encoded_length) return error.CertificateSignatureInvalid;
    const pub_key = Ed25519.PublicKey.fromBytes(encoded_pub_key[0..Ed25519.PublicKey.encoded_length].*) catch |err| switch (err) {
        error.NonCanonical => return error.CertificateSignatureInvalid,
    };
    sig.verify(message, pub_key) catch |err| switch (err) {
        error.IdentityElement => return error.CertificateSignatureInvalid,
        error.NonCanonical => return error.CertificateSignatureInvalid,
        error.SignatureVerificationFailed => return error.CertificateSignatureInvalid,
        error.InvalidEncoding => return error.CertificateSignatureInvalid,
        error.WeakPublicKey => return error.CertificateSignatureInvalid,
    };
}

/// RFC 9881 §2 and draft-ietf-tls-mldsa-06 §3.1 — an ML-DSA certificate
/// signature is pure ML-DSA over the TBSCertificate with the empty FIPS 204
/// context string. The parameter set is fixed by the issuer's key OID. Lengths
/// are checked here so a truncated issuer key and a truncated signature keep
/// distinct errors instead of collapsing into one backend verdict.
fn verifyMlDsa(
    comptime parameter_set: backend.mldsa.ParameterSet,
    message: []const u8,
    encoded_sig: []const u8,
    pub_key_algo: Parsed.PubKeyAlgo,
    encoded_pub_key: []const u8,
) Parsed.VerifyError!void {
    const expected_key: Parsed.PubKeyAlgo = switch (parameter_set) {
        .mldsa44 => .ml_dsa_44,
        .mldsa65 => .ml_dsa_65,
        .mldsa87 => .ml_dsa_87,
    };
    if (std.meta.activeTag(pub_key_algo) != std.meta.activeTag(expected_key))
        return error.CertificateSignatureAlgorithmMismatch;
    if (encoded_pub_key.len != @as(usize, parameter_set.publicKeyLen()))
        return error.CertificatePublicKeyInvalid;
    if (encoded_sig.len != @as(usize, parameter_set.signatureLen()))
        return error.CertificateSignatureInvalidLength;
    return backend.mldsa.verify(
        parameter_set,
        encoded_pub_key,
        message,
        encoded_sig,
    ) catch |err| switch (err) {
        // `verify` passes the empty context and cannot exceed the 255-byte bound.
        error.ContextTooLong => unreachable,
        // Both lengths were checked above, so InvalidEncoding can only mean
        // the signature no longer decodes as one FIPS 204 encoding.
        error.InvalidEncoding, error.SignatureVerificationFailed => error.CertificateSignatureInvalid,
        error.LibcryptoFailed => error.LibcryptoFailed,
    };
}

const Certificate = @This();

pub const der = struct {
    pub const Class = enum(u2) {
        universal,
        application,
        context_specific,
        private,
    };

    pub const PC = enum(u1) {
        primitive,
        constructed,
    };

    pub const Identifier = packed struct(u8) {
        tag: Tag,
        pc: PC,
        class: Class,
    };

    pub const Tag = enum(u5) {
        boolean = 1,
        integer = 2,
        bitstring = 3,
        octetstring = 4,
        null = 5,
        object_identifier = 6,
        sequence = 16,
        sequence_of = 17,
        utc_time = 23,
        generalized_time = 24,
        _,
    };

    pub const Element = struct {
        identifier: Identifier,
        slice: Slice,

        pub const Slice = struct {
            start: u32,
            end: u32,

            pub const empty: Slice = .{ .start = 0, .end = 0 };
        };

        pub const ParseError = error{CertificateFieldHasInvalidLength};

        pub fn parse(bytes: []const u8, index: u32) Element.ParseError!Element {
            var i: usize = index;
            if (i >= bytes.len) return error.CertificateFieldHasInvalidLength;
            const identifier: Identifier = @bitCast(bytes[i]);
            i += 1;
            if (i >= bytes.len) return error.CertificateFieldHasInvalidLength;
            const size_byte = bytes[i];
            i += 1;
            if ((size_byte >> 7) == 0) {
                const end = i + size_byte;
                if (end > bytes.len or end > std.math.maxInt(u32)) return error.CertificateFieldHasInvalidLength;
                return .{
                    .identifier = identifier,
                    .slice = .{
                        .start = @intCast(i),
                        .end = @intCast(end),
                    },
                };
            }

            const len_size: u7 = @truncate(size_byte);
            if (len_size == 0 or len_size > @sizeOf(u32) or i + len_size > bytes.len) {
                return error.CertificateFieldHasInvalidLength;
            }
            // X.690 §8.1.3.5 — long-form lengths are minimally encoded: no
            // leading zero octet and no value that fits the short form.
            if (len_size > 1 and bytes[i] == 0) {
                return error.CertificateFieldHasInvalidLength;
            }

            const end_i = i + len_size;
            var long_form_size: u32 = 0;
            while (i < end_i) : (i += 1) {
                long_form_size = (long_form_size << 8) | bytes[i];
            }
            if (long_form_size < 0x80) return error.CertificateFieldHasInvalidLength;

            const end = i + long_form_size;
            if (end > bytes.len or end > std.math.maxInt(u32)) return error.CertificateFieldHasInvalidLength;
            return .{
                .identifier = identifier,
                .slice = .{
                    .start = @intCast(i),
                    .end = @intCast(end),
                },
            };
        }
    };
};

test {
    _ = Bundle;
}

/// RSA verification primitives. Every input is public, so variable-time
/// modular exponentiation and padding comparisons are acceptable here.
/// No function accepts a private key or produces a signature. A future signing
/// implementation needs a separate private-key type and constant-time,
/// blinded private operations; it cannot inherit this verification path.
pub const rsa = struct {
    const max_modulus_bits = 4096;
    const Uint = std.crypto.ff.Uint(max_modulus_bits);
    const Modulus = std.crypto.ff.Modulus(max_modulus_bits);
    const Fe = Modulus.Fe;

    /// RFC 3447 8.1 RSASSA-PSS, verification only. CertificateVerify and
    /// PSS-signed certificate chains share this path with their own key floors.
    pub const PSSSignature = struct {
        pub const VerifyError = EncryptError || error{InvalidSignature};
        pub const VerifyDerError = der.Element.ParseError || error{
            CertificateFieldHasWrongDataType,
            CertificatePublicKeyInvalid,
            CertificateSignatureAlgorithmMismatch,
            CertificateSignatureInvalidLength,
            CertificateSignatureInvalid,
            CertificateSignatureUnsupportedBitCount,
        };

        /// Verify PSS against an RSAPublicKey DER slice and explicit TLS
        /// parameters. Certificate chains supply parsed SPKI parameters;
        /// CertificateVerify supplies `PssParameters.forTls(Hash)`.
        pub fn verifyDer(
            comptime Hash: type,
            msg: []const u8,
            sig: []const u8,
            pub_key: []const u8,
            comptime min_modulus_bits: u32,
            params: PssParameters,
        ) VerifyDerError!void {
            if (!params.matchesTls(Hash)) return error.CertificateSignatureAlgorithmMismatch;
            const components = try PublicKey.parseDer(pub_key);
            const exponent = components.exponent;
            const modulus = components.modulus;
            if (exponent.len > modulus.len) return error.CertificatePublicKeyInvalid;

            switch (modulus.len) {
                inline 128, 256, 384, 512 => |modulus_len| {
                    const public_key = PublicKey.fromBytes(exponent, modulus) catch
                        return error.CertificatePublicKeyInvalid;
                    if (public_key.n.bits() < min_modulus_bits)
                        return error.CertificatePublicKeyInvalid;
                    if (sig.len != modulus_len) return error.CertificateSignatureInvalidLength;
                    verify(modulus_len, sig[0..modulus_len].*, msg, public_key, Hash) catch
                        return error.CertificateSignatureInvalid;
                },
                else => return error.CertificateSignatureUnsupportedBitCount,
            }
        }

        pub fn verify(
            comptime modulus_len: usize,
            sig: [modulus_len]u8,
            msg: []const u8,
            public_key: PublicKey,
            comptime Hash: type,
        ) VerifyError!void {
            try concatVerify(modulus_len, sig, &.{msg}, public_key, Hash);
        }

        pub fn concatVerify(
            comptime modulus_len: usize,
            sig: [modulus_len]u8,
            msg: []const []const u8,
            public_key: PublicKey,
            comptime Hash: type,
        ) VerifyError!void {
            const mod_bits = public_key.n.bits();
            const em_dec = try applyPublicExponentForVerification(modulus_len, sig, public_key);

            // RFC 8017 §8.1.2 step 2c — EM = I2OSP(m, emLen) with
            // emLen = ceil((modBits - 1) / 8). emLen equals modulus_len unless
            // modBits ≡ 1 (mod 8), which for a full-width modulus means a
            // leading octet of 0x01; then the leading octet of m must be zero
            // and I2OSP drops it. Slice
            // here so EMSA-PSS-VERIFY gets exactly emLen octets: the modulus
            // is the peer's choice, so a valid key whose leading octet is 0x01
            // must not abort the process on a precondition assert.
            const em_bit = mod_bits - 1;
            const em_len = ((em_bit - 1) / 8) + 1;
            if (em_len > modulus_len) return error.InvalidSignature;
            for (em_dec[0 .. modulus_len - em_len]) |octet| {
                if (octet != 0) return error.InvalidSignature;
            }
            const em = em_dec[modulus_len - em_len ..];

            try EMSA_PSS_VERIFY(msg, em, em_bit, Hash.digest_length, Hash);
        }

        fn EMSA_PSS_VERIFY(
            msg: []const []const u8,
            em: []const u8,
            emBit: usize,
            sLen: usize,
            comptime Hash: type,
        ) VerifyError!void {
            // 1.   If the length of M is greater than the input limitation for
            //      the hash function (2^61 - 1 octets for SHA-1), output
            //      "inconsistent" and stop.
            // All the cryptographic hash functions in the standard library have a limit of >= 2^61 - 1.
            // Even then, this check is only there for paranoia. In the context of TLS certificates, emBit cannot exceed 4096.
            if (emBit >= 1 << 61) return error.InvalidSignature;

            // emLen = \ceil(emBits/8)
            const emLen = ((emBit - 1) / 8) + 1;
            assert(emLen == em.len);

            // 2.   Let mHash = Hash(M), an octet string of length hLen.
            var mHash: [Hash.digest_length]u8 = undefined;
            {
                var hasher: Hash = .init(.{});
                for (msg) |part| hasher.update(part);
                hasher.final(&mHash);
            }

            // 3.   If emLen < hLen + sLen + 2, output "inconsistent" and stop.
            if (emLen < Hash.digest_length + sLen + 2) {
                return error.InvalidSignature;
            }

            // 4.   If the rightmost octet of EM does not have hexadecimal value
            //      0xbc, output "inconsistent" and stop.
            if (em[em.len - 1] != 0xbc) {
                return error.InvalidSignature;
            }

            // 5.   Let maskedDB be the leftmost emLen - hLen - 1 octets of EM,
            //      and let H be the next hLen octets.
            const maskedDB = em[0..(emLen - Hash.digest_length - 1)];
            const h = em[(emLen - Hash.digest_length - 1)..(emLen - 1)][0..Hash.digest_length];

            // 6.   If the leftmost 8emLen - emBits bits of the leftmost octet in
            //      maskedDB are not all equal to zero, output "inconsistent" and
            //      stop.
            const zero_bits = emLen * 8 - emBit;
            var mask: u8 = maskedDB[0];
            var i: usize = 0;
            while (i < 8 - zero_bits) : (i += 1) {
                mask = mask >> 1;
            }
            if (mask != 0) {
                return error.InvalidSignature;
            }

            // 7.   Let dbMask = MGF(H, emLen - hLen - 1).
            const mgf_len = emLen - Hash.digest_length - 1;
            var mgf_out_buf: [512]u8 = undefined;
            if (mgf_len > mgf_out_buf.len) { // Modulus > 4096 bits
                return error.InvalidSignature;
            }
            const mgf_out = mgf_out_buf[0 .. ((mgf_len - 1) / Hash.digest_length + 1) * Hash.digest_length];
            var dbMask = try MGF1(Hash, mgf_out, h, mgf_len);

            // 8.   Let DB = maskedDB \xor dbMask.
            i = 0;
            while (i < dbMask.len) : (i += 1) {
                dbMask[i] = maskedDB[i] ^ dbMask[i];
            }

            // 9.   Set the leftmost 8emLen - emBits bits of the leftmost octet
            //      in DB to zero.
            i = 0;
            mask = 0;
            while (i < 8 - zero_bits) : (i += 1) {
                mask = mask << 1;
                mask += 1;
            }
            dbMask[0] = dbMask[0] & mask;

            // 10.  If the emLen - hLen - sLen - 2 leftmost octets of DB are not
            //      zero or if the octet at position emLen - hLen - sLen - 1 (the
            //      leftmost position is "position 1") does not have hexadecimal
            //      value 0x01, output "inconsistent" and stop.
            //
            // Every padding octet is checked, not just the one beside the
            // 0x01. A one-octet check leaves the rest of PS unconstrained, and
            // a small public exponent turns that slack into a signature
            // forgery rather than a padding quibble. This fork added the full
            // check when #183 made the verifier reachable from the handshake;
            // std's copy still has the one-octet form.
            const ps_len = mgf_len - sLen - 1;
            for (dbMask[0..ps_len]) |octet| {
                if (octet != 0) return error.InvalidSignature;
            }

            if (dbMask[ps_len] != 0x01) {
                return error.InvalidSignature;
            }

            // 11.  Let salt be the last sLen octets of DB.
            const salt = dbMask[(mgf_len - sLen)..];

            // 12.  Let
            //         M' = (0x)00 00 00 00 00 00 00 00 || mHash || salt ;
            //      M' is an octet string of length 8 + hLen + sLen with eight
            //      initial zero octets.
            if (sLen > Hash.digest_length) { // A seed larger than the hash length would be useless
                return error.InvalidSignature;
            }
            var m_p_buf: [8 + Hash.digest_length + Hash.digest_length]u8 = undefined;
            var m_p = m_p_buf[0 .. 8 + Hash.digest_length + sLen];
            std.mem.copyForwards(u8, m_p, &(@as([8]u8, @splat(0))));
            std.mem.copyForwards(u8, m_p[8..], &mHash);
            std.mem.copyForwards(u8, m_p[(8 + Hash.digest_length)..], salt);

            // 13.  Let H' = Hash(M'), an octet string of length hLen.
            var h_p: [Hash.digest_length]u8 = undefined;
            Hash.hash(m_p, &h_p, .{});

            // 14.  If H = H', output "consistent".  Otherwise, output
            //      "inconsistent".
            if (!std.mem.eql(u8, h, &h_p)) {
                return error.InvalidSignature;
            }
        }

        fn MGF1(
            comptime Hash: type,
            out: []u8,
            seed: *const [Hash.digest_length]u8,
            len: usize,
        ) ![]u8 {
            var counter: u32 = 0;
            var idx: usize = 0;
            var hash = seed.* ++ @as([4]u8, undefined);

            while (idx < len) {
                std.mem.writeInt(u32, hash[seed.len..][0..4], counter, .big);
                Hash.hash(&hash, out[idx..][0..Hash.digest_length], .{});
                idx += Hash.digest_length;
                counter += 1;
            }

            return out[0..len];
        }
    };

    /// RFC 3447 8.2 RSASSA-PKCS1-v1_5, verification only.
    pub const PKCS1v1_5Signature = struct {
        pub const VerifyError = EncryptError || error{InvalidSignature};
        pub const VerifyDerError = der.Element.ParseError || error{
            CertificateFieldHasWrongDataType,
            CertificatePublicKeyInvalid,
            CertificateSignatureInvalidLength,
            CertificateSignatureInvalid,
            CertificateSignatureUnsupportedBitCount,
        };

        /// Verify a signature over `msg` against an RSAPublicKey DER slice.
        /// The signature length must equal the modulus length before the
        /// fixed-size public operation. A short or long input never gets
        /// zero-padded into a plausible signature.
        pub fn verifyDer(
            comptime Hash: type,
            msg: []const u8,
            sig: []const u8,
            pub_key: []const u8,
        ) VerifyDerError!void {
            const components = try PublicKey.parseDer(pub_key);
            const exponent = components.exponent;
            const modulus = components.modulus;
            if (exponent.len > modulus.len) return error.CertificatePublicKeyInvalid;
            if (sig.len != modulus.len) return error.CertificateSignatureInvalidLength;

            switch (modulus.len) {
                inline 128, 256, 384, 512 => |modulus_len| {
                    const public_key = PublicKey.fromBytes(exponent, modulus) catch
                        return error.CertificateSignatureInvalid;
                    verify(modulus_len, sig[0..modulus_len].*, msg, public_key, Hash) catch
                        return error.CertificateSignatureInvalid;
                },
                else => return error.CertificateSignatureUnsupportedBitCount,
            }
        }

        pub fn verify(
            comptime modulus_len: usize,
            sig: [modulus_len]u8,
            msg: []const u8,
            public_key: PublicKey,
            comptime Hash: type,
        ) VerifyError!void {
            try concatVerify(modulus_len, sig, &.{msg}, public_key, Hash);
        }

        pub fn concatVerify(
            comptime modulus_len: usize,
            sig: [modulus_len]u8,
            msg: []const []const u8,
            public_key: PublicKey,
            comptime Hash: type,
        ) VerifyError!void {
            const em_dec = try applyPublicExponentForVerification(modulus_len, sig, public_key);
            const em = try EMSA_PKCS1_V1_5_ENCODE(msg, modulus_len, Hash);
            // Both values are public after the RSA operation. Variable-time
            // comparison is safe for verification and must not move to signing.
            if (!std.mem.eql(u8, &em_dec, &em)) return error.InvalidSignature;
        }

        fn EMSA_PKCS1_V1_5_ENCODE(
            msg: []const []const u8,
            comptime emLen: usize,
            comptime Hash: type,
        ) VerifyError![emLen]u8 {
            comptime var em_index = emLen;
            var em: [emLen]u8 = undefined;

            // 1. Apply the hash function to the message M to produce a hash value
            //    H:
            //
            //       H = Hash(M).
            //
            //    If the hash function outputs "message too long," output "message
            //    too long" and stop.
            var hasher: Hash = .init(.{});
            for (msg) |part| hasher.update(part);
            em_index -= Hash.digest_length;
            hasher.final(em[em_index..]);

            // 2. Encode the algorithm ID for the hash function and the hash value
            //    into an ASN.1 value of type DigestInfo (see Appendix A.2.4) with
            //    the Distinguished Encoding Rules (DER), where the type DigestInfo
            //    has the syntax
            //
            //    DigestInfo ::= SEQUENCE {
            //        digestAlgorithm AlgorithmIdentifier,
            //        digest OCTET STRING
            //    }
            //
            //    The first field identifies the hash function and the second
            //    contains the hash value.  Let T be the DER encoding of the
            //    DigestInfo value (see the notes below) and let tLen be the length
            //    in octets of T.
            const hash_der: []const u8 = &switch (Hash) {
                crypto.hash.Sha1 => .{
                    0x30, 0x21, 0x30, 0x09, 0x06, 0x05, 0x2b, 0x0e,
                    0x03, 0x02, 0x1a, 0x05, 0x00, 0x04, 0x14,
                },
                crypto.hash.sha2.Sha224 => .{
                    0x30, 0x2d, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86,
                    0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x04, 0x05,
                    0x00, 0x04, 0x1c,
                },
                crypto.hash.sha2.Sha256 => .{
                    0x30, 0x31, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86,
                    0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01, 0x05,
                    0x00, 0x04, 0x20,
                },
                crypto.hash.sha2.Sha384 => .{
                    0x30, 0x41, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86,
                    0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x02, 0x05,
                    0x00, 0x04, 0x30,
                },
                crypto.hash.sha2.Sha512 => .{
                    0x30, 0x51, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86,
                    0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x03, 0x05,
                    0x00, 0x04, 0x40,
                },
                else => @compileError("unreachable"),
            };
            em_index -= hash_der.len;
            @memcpy(em[em_index..][0..hash_der.len], hash_der);

            // 3. If emLen < tLen + 11, output "intended encoded message length too
            //    short" and stop.

            // 4. Generate an octet string PS consisting of emLen - tLen - 3 octets
            //    with hexadecimal value 0xff.  The length of PS will be at least 8
            //    octets.
            em_index -= 1;
            @memset(em[2..em_index], 0xff);

            // 5. Concatenate PS, the DER encoding T, and other padding to form the
            //    encoded message EM as
            //
            //       EM = 0x00 || 0x01 || PS || 0x00 || T.
            em[em_index] = 0x00;
            em[1] = 0x01;
            em[0] = 0x00;

            // 6. Output EM.
            return em;
        }
    };

    pub const PublicKey = struct {
        n: Modulus,
        e: Fe,

        pub const FromBytesError = error{CertificatePublicKeyInvalid};

        pub fn fromBytes(
            pub_bytes: []const u8,
            modulus_bytes: []const u8,
        ) FromBytesError!PublicKey {
            // Reject modulus below 512 bits.
            // 512-bit RSA was factored in 1999, so this limit barely means anything,
            // but establish some limit now to ratchet in what we can.
            const _n = Modulus.fromBytes(
                modulus_bytes,
                .big,
            ) catch return error.CertificatePublicKeyInvalid;
            if (_n.bits() < 512) return error.CertificatePublicKeyInvalid;

            // Exponent must be odd and greater than 2.
            // Also, it must be less than 2^32 to mitigate DoS attacks.
            // Windows CryptoAPI doesn't support values larger than 32 bits [1], so it is
            // unlikely that exponents larger than 32 bits are being used for anything
            // Windows commonly does.
            // [1] https://learn.microsoft.com/en-us/windows/win32/api/wincrypt/ns-wincrypt-rsapubkey
            //
            // The cap is on the value, not the encoding: RFC 8017 §A.1.2 encodes
            // a positive INTEGER whose high bit is set with a leading 0x00, so
            // e = 0x80000001 arrives as five octets and is still a 32-bit
            // exponent. Drop the sign octets before the width check.
            var e_offset: usize = 0;
            while (e_offset < pub_bytes.len and pub_bytes[e_offset] == 0) : (e_offset += 1) {}
            const e_bytes = pub_bytes[e_offset..];
            if (e_bytes.len == 0 or e_bytes.len > 4) return error.CertificatePublicKeyInvalid;
            const _e = Fe.fromBytes(
                _n,
                e_bytes,
                .big,
            ) catch return error.CertificatePublicKeyInvalid;
            if (!_e.isOdd()) return error.CertificatePublicKeyInvalid;
            const e_v = _e.toPrimitive(u32) catch return error.CertificatePublicKeyInvalid;
            if (e_v < 2) return error.CertificatePublicKeyInvalid;

            return .{
                .n = _n,
                .e = _e,
            };
        }

        pub const ParseDerError = der.Element.ParseError || error{CertificateFieldHasWrongDataType};

        pub fn parseDer(pub_key: []const u8) ParseDerError!struct {
            modulus: []const u8,
            exponent: []const u8,
        } {
            const pub_key_seq = try der.Element.parse(pub_key, 0);
            if (pub_key_seq.identifier.class != .universal or
                pub_key_seq.identifier.tag != .sequence or
                pub_key_seq.identifier.pc != .constructed)
                return error.CertificateFieldHasWrongDataType;
            const modulus_elem = try der.Element.parse(pub_key, pub_key_seq.slice.start);
            const exponent_elem = try der.Element.parse(pub_key, modulus_elem.slice.end);
            // The RSAPublicKey must be the whole input: RFC 8017 §A.1.1 defines
            // it as exactly one SEQUENCE of two INTEGERs, and a caller that
            // hands us more (or a shorter sequence than its wrapper claimed)
            // is not describing one key.
            if (exponent_elem.slice.end != pub_key.len or pub_key_seq.slice.end != pub_key.len)
                return error.CertificateFieldHasWrongDataType;
            return .{
                .modulus = try positiveInteger(pub_key, modulus_elem),
                .exponent = try positiveInteger(pub_key, exponent_elem),
            };
        }

        /// X.690 §8.3.2 — return the unsigned magnitude of one positive,
        /// minimally encoded INTEGER. DER is signed, so accepting a high bit
        /// without its sign octet would reinterpret a negative value.
        fn positiveInteger(bytes: []const u8, elem: der.Element) ParseDerError![]const u8 {
            if (elem.identifier.class != .universal or
                elem.identifier.tag != .integer or
                elem.identifier.pc != .primitive)
                return error.CertificateFieldHasWrongDataType;
            const raw = bytes[elem.slice.start..elem.slice.end];
            if (raw.len == 0 or raw[0] & 0x80 != 0)
                return error.CertificateFieldHasWrongDataType;
            if (raw.len > 1 and raw[0] == 0) {
                if (raw[1] & 0x80 == 0) return error.CertificateFieldHasWrongDataType;
                return raw[1..];
            }
            return raw;
        }

        // RFC 8017 §A.1.1, X.690 §8.3.2 — both RSA integers are positive
        // and minimal. A required sign octet is not a redundant leading zero.
        test "rsa.PublicKey.parseDer: positive minimal INTEGERs only" {
            const valid = "\x30\x07\x02\x02\x00\x80\x02\x01\x03";
            const parsed = try PublicKey.parseDer(valid);
            try testing.expectEqualSlices(u8, "\x80", parsed.modulus);
            try testing.expectEqualSlices(u8, "\x03", parsed.exponent);

            try testing.expectError(
                error.CertificateFieldHasWrongDataType,
                PublicKey.parseDer("\x30\x06\x02\x01\x80\x02\x01\x03"),
            );
            try testing.expectError(
                error.CertificateFieldHasWrongDataType,
                PublicKey.parseDer("\x30\x07\x02\x02\x00\x01\x02\x01\x03"),
            );
        }
    };

    // RFC 8017 §9.1.2 step 10 — every one of the emLen-hLen-sLen-2 leftmost
    // DB octets must be zero, not only the one beside the 0x01 separator. A
    // verifier that checks one octet leaves the rest of PS unconstrained, and
    // with a small public exponent that is a forgery rather than a padding
    // quibble: the attacker fixes the constrained tail of the encoding, then
    // takes an integer cube root of EM + k*n. This builds a well-formed EM,
    // requires it to verify, flips one PS octet far from the separator, and
    // requires rejection. No private key is involved.
    test "rsa.PSSSignature: a non-zero PS octet is rejected (RFC 8017 §9.1.2 step 10)" {
        const Sha256 = std.crypto.hash.sha2.Sha256;
        const em_len = 128;
        // emBits = 8*emLen makes step 6's leftmost-bit mask a no-op, so step
        // 10 is the only check under test.
        const em_bit = em_len * 8;
        const msg = "pss padding octet test";

        var m_hash: [32]u8 = undefined;
        Sha256.hash(msg, &m_hash, .{});

        var h: [32]u8 = undefined;
        {
            const salt: [32]u8 = @splat(0x5a);
            var hasher: Sha256 = .init(.{});
            hasher.update(&@as([8]u8, @splat(0)));
            hasher.update(&m_hash);
            hasher.update(&salt);
            hasher.final(&h);
        }

        const mgf_len = em_len - 32 - 1;
        const ps_len = mgf_len - 32 - 1;
        var db: [mgf_len]u8 = @splat(0);
        db[ps_len] = 0x01;
        const salt: [32]u8 = @splat(0x5a);
        @memcpy(db[mgf_len - 32 ..], &salt);

        // MGF1 fills whole hash blocks, so the output buffer is rounded up.
        var mask_buf: [128]u8 = undefined;
        const mask_out = mask_buf[0 .. ((mgf_len - 1) / 32 + 1) * 32];
        const mask = try rsa.PSSSignature.MGF1(Sha256, mask_out, &h, mgf_len);

        var em: [em_len]u8 = undefined;
        for (0..mgf_len) |i| em[i] = db[i] ^ mask[i];
        @memcpy(em[mgf_len..][0..32], &h);
        em[em_len - 1] = 0xbc;

        const parts = [_][]const u8{msg};
        try rsa.PSSSignature.EMSA_PSS_VERIFY(&parts, &em, em_bit, 32, Sha256);

        // Every padding octet matters, so flip each one in turn. A one-octet
        // check sees only the last of the `ps_len` flips.
        for (0..ps_len) |i| {
            em[i] ^= 0xff;
            try testing.expectError(
                error.InvalidSignature,
                rsa.PSSSignature.EMSA_PSS_VERIFY(&parts, &em, em_bit, 32, Sha256),
            );
            em[i] ^= 0xff;
        }
    }

    const EncryptError = error{MessageTooLong};

    /// The public RSA operation, private to this verification-only module.
    /// Keeping it out of the public API prevents a signing path from
    /// accidentally treating it as a private-key operation.
    fn applyPublicExponentForVerification(
        comptime modulus_len: usize,
        msg: [modulus_len]u8,
        public_key: PublicKey,
    ) EncryptError![modulus_len]u8 {
        const m = Fe.fromBytes(public_key.n, &msg, .big) catch return error.MessageTooLong;
        const e = public_key.n.powPublic(m, public_key.e) catch unreachable;
        var res: [modulus_len]u8 = undefined;
        e.toBytes(&res, .big) catch unreachable;
        return res;
    }
};
