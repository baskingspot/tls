//! TLS Alert protocol.
//!
//! RFC 8446 §6

const std = @import("std");
const testing = std.testing;

const HandshakeError = @import("errors.zig").HandshakeError;
const frame = @import("frame.zig");
const fuzz_compat = @import("fuzz_compat.zig");

pub const Level = enum(u8) {
    warning = 1,
    fatal = 2,
    _,
};

pub const Description = enum(u8) {
    close_notify = 0,
    unexpected_message = 10,
    bad_record_mac = 20,
    record_overflow = 22,
    handshake_failure = 40,
    bad_certificate = 42,
    unsupported_certificate = 43,
    certificate_revoked = 44,
    certificate_expired = 45,
    certificate_unknown = 46,
    illegal_parameter = 47,
    unknown_ca = 48,
    access_denied = 49,
    decode_error = 50,
    decrypt_error = 51,
    protocol_version = 70,
    insufficient_security = 71,
    internal_error = 80,
    inappropriate_fallback = 86,
    user_canceled = 90,
    missing_extension = 109,
    unsupported_extension = 110,
    unrecognized_name = 112,
    bad_certificate_status_response = 113,
    unknown_psk_identity = 115,
    certificate_required = 116,
    no_application_protocol = 120,
    _,
};

pub const Alert = struct {
    level: Level,
    description: Description,

    pub inline fn isCloseNotify(self: Alert) bool {
        return self.description == .close_notify;
    }

    pub inline fn isFatal(self: Alert) bool {
        return switch (self.description) {
            .close_notify, .user_canceled => false,
            else => true,
        };
    }
};

pub const ParseError = error{ UnexpectedEof, InvalidAlertLength };

pub fn parse(msg: []const u8) ParseError!Alert {
    if (msg.len < 2) return error.UnexpectedEof;
    if (msg.len != 2) return error.InvalidAlertLength;
    return .{
        .level = @fromBackingInt(msg[0]),
        .description = @fromBackingInt(msg[1]),
    };
}

pub fn encode(out: []u8, level: Level, description: Description) error{BufferTooShort}![]u8 {
    if (out.len < 2) return error.BufferTooShort;
    out[0] = @backingInt(level);
    out[1] = @backingInt(description);
    return out[0..2];
}

pub fn plaintextRecord(msg: *const [2]u8, out: []u8) error{BufferTooShort}![]u8 {
    const total = frame.header_len + msg.len;
    if (out.len < total) return error.BufferTooShort;
    const header: frame.Header = .init(.alert, msg.len);
    header.write(out[0..frame.header_len]);
    out[frame.header_len..][0..msg.len].* = msg.*;
    return out[0..total];
}

/// Map any error to the alert to send the peer, or null when nothing should be
/// sent. Errors outside the engine's own set carry no protocol meaning, so
/// they answer `internal_error`, which is what this returned for them before
/// the closed-set mapping existed.
///
/// Prefer `alertForHandshakeError` where the type is already the engine's: the
/// scan below is only here for callers holding `anyerror`.
pub fn alertForError(err: anyerror) ?Description {
    // The engine set is closed at compile time, so this walks exactly its
    // members and hands each match to the exhaustive table. A name scan is the
    // only way to bridge `anyerror` into a narrower set without an unsafe
    // cast; it runs once per failed connection and never in a success path.
    const names = @typeInfo(HandshakeError).error_set.error_names orelse
        @compileError("HandshakeError must be a closed error set");
    inline for (names) |name| {
        if (err == @field(HandshakeError, name))
            return alertForHandshakeError(@field(HandshakeError, name));
    }
    return .internal_error;
}

/// Map a TLS engine error to the alert to send the peer, or null when nothing
/// should be sent. RFC 8446 §6.2 — error alerts should be as specific as the
/// protocol defines.
///
/// The switch is exhaustive over `HandshakeError`, with no `else` arm: a new
/// engine error is a compile error here until someone decides what the peer is
/// told about it. A silent fall-through to `internal_error` is exactly what
/// this shape prevents (#171).
///
/// `error.PeerAlert` is null: the peer already sent its own alert, and answering
/// it with a second alert, let alone `internal_error`, blames the wrong side.
/// RFC 8446 §6.2 says close without more data in that case.
pub fn alertForHandshakeError(err: HandshakeError) ?Description {
    return switch (err) {
        error.PeerAlert => null,
        error.AuthenticationFailed => .bad_record_mac,
        // RFC 8446 §4.2.10 — the §4.2.10 decline path deliberately tolerates a
        // bounded number of deprotection failures (in-flight 0-RTT records);
        // once the budget is spent the remaining failures are ordinary §5.2
        // failures to deprotect.
        error.EarlyDataSkipLimitExceeded => .bad_record_mac,
        error.SignatureVerificationFailed,
        error.InvalidVerifyData,
        error.InvalidPskBinder,
        // RFC 8446 §6.2 names this case: decrypt_error covers "a certificate
        // signature that did not verify".
        error.CertificateSignatureInvalid,
        => .decrypt_error,
        error.EmptyCertificateList,
        error.EmptyTicket,
        error.InvalidAlertLength,
        error.InvalidEncoding,
        error.InvalidEnumTag,
        error.InvalidExtensionLength,
        error.InvalidHandshakeLength,
        error.InvalidVectorLength,
        error.UnexpectedEof,
        error.IncompleteRecord,
        error.RecordTooShort,
        error.InvalidInnerPlaintext,
        => .decode_error,
        error.MissingTrustAnchor,
        error.CertificateIssuerNotFound,
        => .unknown_ca,
        error.CertificateExpired,
        error.CertificateNotYetValid,
        => .certificate_expired,
        error.CertificateKeyUsageRejected,
        error.CertificateExtendedKeyUsageRejected,
        error.CertificateSignatureAlgorithmRejected,
        error.CertificateSignatureAlgorithmUnsupported,
        error.UnsupportedCertificateVersion,
        error.CertificateUnsupportedCriticalExtension,
        error.UnsupportedClientCertificate,
        error.CertificateKeyTooLarge,
        => .unsupported_certificate,
        error.CertificateLeafPolicyRejected => .bad_certificate,
        error.CertificateHostMismatch,
        error.CertificateNameConstraintViolation,
        error.CertificateNameConstraintUnsupported,
        => .certificate_unknown,
        error.CertificateFieldHasInvalidLength,
        error.CertificateFieldHasWrongDataType,
        error.CertificateHasInvalidBitString,
        error.CertificateTimeInvalid,
        error.CertificateHasUnrecognizedObjectId,
        error.CertificateIssuerMismatch,
        error.CertificateIssuerNotCa,
        error.CertificatePathLengthExceeded,
        error.CertificatePublicKeyInvalid,
        error.CertificateSignatureAlgorithmMismatch,
        error.CertificateSignatureInvalidLength,
        => .bad_certificate,
        error.MissingExtension,
        error.MissingSignatureAlgorithmsExtension,
        error.MissingRequiredExtension,
        => .missing_extension,
        error.UnsupportedExtension => .unsupported_extension,
        error.UnsupportedTlsVersion => .protocol_version,
        error.RecordTooLarge => .record_overflow,
        error.UnsupportedCipherSuite,
        error.UnsupportedKeyShare,
        // RFC 8446 §4.2.7 and §6.2 — the server's configured group policy
        // excluded every implemented group the ClientHello offered.
        error.KeyExchangePolicyRejected,
        // RFC 8446 §4.2.3, §4.4.3, and §6.2 — no offered CertificateVerify
        // scheme overlaps this build or matches the configured credential and
        // its signing capability. A peer-selected forbidden scheme remains an
        // illegal_parameter below.
        error.NoCommonSignatureScheme,
        // RFC 8446 §6.2 — the caller's strict hybrid policy left no acceptable
        // key-exchange group among the ones offered.
        error.ClassicalKeyExchangeRejected,
        => .handshake_failure,
        // Server admission bound, not a peer violation: the ClientHello is
        // protocol-legal but offers more PSK identities than the server's
        // fixed-capacity HelloRetryRequest retention can hold (RFC 8446
        // §4.1.2 continuity requires retaining them).
        error.TooManyPskIdentities => .handshake_failure,
        error.NoApplicationProtocol => .no_application_protocol,
        error.ClientCertificateRequired => .certificate_required,
        error.DuplicateExtension,
        error.DuplicateKeyShare,
        error.InvalidCompressionMethod,
        error.InvalidSessionIdEcho,
        error.UnexpectedCertificateRequestContext,
        error.UnexpectedExtension,
        error.IllegalParameter,
        error.IdentityElement,
        error.MalformedKeyShare,
        // RFC 8449 §4 — values below 64 are always illegal; a TLS 1.3 client
        // may also reject a server value above 2^14+1.
        error.RecordSizeLimitTooSmall,
        error.RecordSizeLimitTooLarge,
        error.UnofferedAlpnProtocol,
        error.UnsupportedGroup,
        error.GroupNotOffered,
        error.UnsupportedKeyShareGroup,
        error.UnsupportedSignatureScheme,
        error.SignatureSchemeNotOffered,
        => .illegal_parameter,
        error.InvalidHandshakeType,
        error.WrongLevel,
        error.UnexpectedRecord,
        error.UnexpectedMessage,
        // RFC 8446 §6.2 — unexpected_message covers "an unexpected handshake
        // message ... or a record with an incorrect content type". These are
        // all that, plus the flood bounds below, where the peer keeps sending
        // a message the state had already finished with.
        error.HelloRetryRequest,
        error.NotHelloRetryRequest,
        error.UnexpectedContentType,
        error.TooManyKeyUpdates,
        error.TooManyNewSessionTickets,
        => .unexpected_message,
        // RFC 8446 §6.2 decode_error — the peer's field was out of range. A
        // server's ALPN extension carries exactly one protocol name (RFC 7301
        // §3.1), so a zero-length name or a second entry is a decode failure.
        // `EmptyAlpnProtocol` is raised on the encoder side too, for our own
        // offered list; there is no peer to alert on that path.
        error.EmptyAlpnProtocol,
        error.TooManyAlpnProtocols,
        => .decode_error,
        error.CertificateChainTooLong,
        error.CertificateHasDuplicateExtension,
        => .bad_certificate,
        // We understand the algorithm but not this parameterization of it,
        // which is the same verdict as CertificateSignatureAlgorithmUnsupported.
        error.CertificateSignatureUnsupportedBitCount,
        error.CertificateSignatureNamedCurveUnsupported,
        => .unsupported_certificate,

        // Ours: the peer said nothing wrong.
        // RFC 8446 §6.2 internal_error: "an internal error unrelated to
        // the peer or the correctness of the protocol". These are
        // deliberate, not fall-throughs: each has a reason below, and the
        // switch has no `else`.
        //
        // A caller buffer that cannot hold what the peer sent is a sizing
        // decision the caller made. The peer's chain is not corrupt because it
        // is larger than our storage.
        error.BufferTooShort,
        error.HandshakeBufferTooShort,
        error.ClientCertificateTooLarge,
        => .internal_error,
        // Our own encoding of caller-supplied configuration.
        error.InvalidServerName,
        error.ServerNameTooLong,
        error.IdentityTooLong,
        error.EmptyIdentity,
        error.PskTooShort,
        error.PskTooLong,
        error.TicketServerNameMismatch,
        error.InvalidBinderLength,
        error.ClientHelloTooLarge,
        error.TooManyAlpnBytes,
        error.AlpnProtocolTooLong,
        => .internal_error,
        // Configuration the caller owes us, or a backend capability the build
        // does not have.
        error.MissingServerCredentials,
        error.EmptyCertificateChain,
        error.InvalidCertificate,
        error.UnsupportedCertificateSignatureAlgorithm,
        error.DeterministicNonceUnsupported,
        error.InvalidHybridPolicy,
        error.InvalidClassicalPolicy,
        error.InvalidKemPolicy,
        error.HybridGroupUnavailable,
        error.ClassicalGroupUnavailable,
        error.KemGroupUnavailable,
        error.EmptyCipherSuites,
        error.EmptyAdvertisedGroups,
        error.EmptyKeyShareGroups,
        error.UnsupportedPrimitive,
        error.MissingP384KeyPair,
        error.MissingKeyPairs,
        error.HybridServerUnsupported,
        error.TicketLifetimeTooLong,
        error.TicketNonceTooLong,
        error.TicketTooLong,
        error.TicketTooLarge,
        error.PeerShareStorageTooSmall,
        => .internal_error,
        // Our own storage, counters, and provider calls. Nothing here can be
        // caused by a well-behaved peer's bytes; the list is the whole
        // `classify` internal bucket, so it stays exhaustive as that grows.
        error.AeadEncryptFailed,
        error.QueueFull,
        error.NoPeerSharesRetained,
        error.AeadSetupFailed,
        error.ExtensionSinkFull,
        error.EarlyDataUnsupported,
        error.ReservedExtension,
        error.ExtensionTooLong,
        // RFC 8446 §5.5 — local TX application-data usage limit: send
        // KeyUpdate before more application data. RX does not enforce the
        // peer's limit, so this is not caused by peer bytes.
        error.KeyUpdateRequired,
        error.LibcryptoFailed,
        error.PendingKeyUpdateResponse,
        error.PendingWrite,
        error.PlaintextTooLarge,
        error.MessageTooLong,
        error.RequestContextTooLong,
        error.SequenceNumberOverflow,
        error.InputAliasesOutput,
        error.SliceLengthMismatch,
        => .internal_error,
    };
}

// RFC 8446 §6.1 — closure alerts
test "parse: close_notify" {
    const a = try parse(&.{ 1, 0 });
    try testing.expectEqual(.warning, a.level);
    try testing.expectEqual(.close_notify, a.description);
    try testing.expect(a.isCloseNotify());
}

// RFC 8446 §6.2 — error alerts are treated as fatal regardless of the legacy
// AlertLevel byte.
test "parse: warning-level error alert is fatal" {
    const a = try parse(&.{ 1, 10 });
    try testing.expectEqual(.warning, a.level);
    try testing.expectEqual(.unexpected_message, a.description);
    try testing.expect(a.isFatal());
}

// RFC 8446 §6.2 — unknown alert descriptions are error alerts in TLS 1.3.
test "parse: unknown alert description is fatal" {
    const a = try parse(&.{ 1, 222 });
    try testing.expectEqual(@as(u8, 222), @backingInt(a.description));
    try testing.expect(a.isFatal());
}

// RFC 8446 §6.1 — user_canceled is a closure alert, not a §6.2 fatal alert.
test "parse: user_canceled is not fatal" {
    const a = try parse(&.{ 1, 90 });
    try testing.expectEqual(.warning, a.level);
    try testing.expectEqual(.user_canceled, a.description);
    try testing.expect(!a.isFatal());
}

test "parse: truncated" {
    try testing.expectError(error.UnexpectedEof, parse(&.{1}));
}

// RFC 8446 §5.1 — Alert messages must not be coalesced in one record.
test "parse: rejects coalesced alert bytes" {
    try testing.expectError(error.InvalidAlertLength, parse(&.{ 1, 0, 1, 0 }));
}

test "encode" {
    var buf: [2]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{ 2, 50 }, try encode(&buf, .fatal, .decode_error));
}

// RFC 8446 §6 — Alert messages are exactly two bytes; fuzz arbitrary inputs to
// ensure parse rejects truncation and never crashes. Run with `just fuzz 100K`.
fn fuzzParse(_: void, input: []const u8) anyerror!void {
    _ = parse(input) catch return;
}

test "fuzz: parse handles arbitrary input" {
    try fuzz_compat.fuzzBytes(fuzzParse, {}, .{ .corpus = &.{ &.{ 1, 0 }, &.{ 2, 10 } } });
}

// RFC 8446 §6.2 — certificate-processing failures are mapped to
// certificate-related alerts for callers to send through the Sans-I/O API.
test "alertForError: certificate failures map to certificate alerts" {
    const cases = [_]struct {
        err: HandshakeError,
        description: Description,
    }{
        .{ .err = error.MissingTrustAnchor, .description = .unknown_ca },
        .{ .err = error.CertificateIssuerNotFound, .description = .unknown_ca },
        .{ .err = error.CertificateExpired, .description = .certificate_expired },
        .{ .err = error.CertificateNotYetValid, .description = .certificate_expired },
        .{
            .err = error.CertificateKeyUsageRejected,
            .description = .unsupported_certificate,
        },
        .{
            .err = error.CertificateExtendedKeyUsageRejected,
            .description = .unsupported_certificate,
        },
        .{
            .err = error.CertificateSignatureAlgorithmRejected,
            .description = .unsupported_certificate,
        },
        .{
            .err = error.CertificateSignatureAlgorithmUnsupported,
            .description = .unsupported_certificate,
        },
        .{ .err = error.UnsupportedCertificateVersion, .description = .unsupported_certificate },
        .{
            .err = error.CertificateUnsupportedCriticalExtension,
            .description = .unsupported_certificate,
        },
        .{ .err = error.UnsupportedClientCertificate, .description = .unsupported_certificate },
        .{ .err = error.CertificateKeyTooLarge, .description = .unsupported_certificate },
        .{ .err = error.CertificateLeafPolicyRejected, .description = .bad_certificate },
        .{ .err = error.CertificateHostMismatch, .description = .certificate_unknown },
        .{ .err = error.CertificateNameConstraintViolation, .description = .certificate_unknown },
        .{ .err = error.CertificateNameConstraintUnsupported, .description = .certificate_unknown },
        .{ .err = error.CertificateFieldHasInvalidLength, .description = .bad_certificate },
        .{ .err = error.CertificateFieldHasWrongDataType, .description = .bad_certificate },
        .{ .err = error.CertificateHasInvalidBitString, .description = .bad_certificate },
        .{ .err = error.CertificateTimeInvalid, .description = .bad_certificate },
        .{ .err = error.CertificateHasUnrecognizedObjectId, .description = .bad_certificate },
        .{ .err = error.CertificateIssuerMismatch, .description = .bad_certificate },
        .{ .err = error.CertificateIssuerNotCa, .description = .bad_certificate },
        .{ .err = error.CertificatePathLengthExceeded, .description = .bad_certificate },
        .{ .err = error.CertificatePublicKeyInvalid, .description = .bad_certificate },
        .{ .err = error.CertificateSignatureAlgorithmMismatch, .description = .bad_certificate },
        .{ .err = error.CertificateSignatureInvalidLength, .description = .bad_certificate },
        .{ .err = error.ClientCertificateRequired, .description = .certificate_required },
    };
    for (cases) |case| try testing.expectEqual(case.description, alertForError(case.err).?);
}

// RFC 8446 §6.2 — decode failures use decode_error, malformed handshake
// sequencing uses unexpected_message, and semantic protocol violations use the
// more specific alert when TLS 1.3 defines one.
test "alertForError: parser and semantic failures map to protocol alerts" {
    const cases = [_]struct {
        err: HandshakeError,
        description: Description,
    }{
        .{ .err = error.AuthenticationFailed, .description = .bad_record_mac },
        .{ .err = error.EarlyDataSkipLimitExceeded, .description = .bad_record_mac },
        .{ .err = error.SignatureVerificationFailed, .description = .decrypt_error },
        .{ .err = error.InvalidVerifyData, .description = .decrypt_error },
        .{ .err = error.UnexpectedEof, .description = .decode_error },
        .{ .err = error.EmptyCertificateList, .description = .decode_error },
        .{ .err = error.EmptyTicket, .description = .decode_error },
        .{ .err = error.InvalidAlertLength, .description = .decode_error },
        .{ .err = error.InvalidEncoding, .description = .decode_error },
        .{ .err = error.InvalidEnumTag, .description = .decode_error },
        .{ .err = error.InvalidExtensionLength, .description = .decode_error },
        .{ .err = error.InvalidHandshakeLength, .description = .decode_error },
        .{ .err = error.InvalidVectorLength, .description = .decode_error },
        .{ .err = error.IncompleteRecord, .description = .decode_error },
        .{ .err = error.RecordTooShort, .description = .decode_error },
        .{ .err = error.InvalidInnerPlaintext, .description = .decode_error },
        .{ .err = error.InvalidHandshakeType, .description = .unexpected_message },
        .{ .err = error.UnexpectedRecord, .description = .unexpected_message },
        .{ .err = error.UnexpectedMessage, .description = .unexpected_message },
        .{ .err = error.MissingExtension, .description = .missing_extension },
        .{ .err = error.MissingSignatureAlgorithmsExtension, .description = .missing_extension },
        .{ .err = error.UnsupportedExtension, .description = .unsupported_extension },
        .{ .err = error.UnsupportedTlsVersion, .description = .protocol_version },
        .{ .err = error.RecordTooLarge, .description = .record_overflow },
        .{ .err = error.UnsupportedCipherSuite, .description = .handshake_failure },
        .{ .err = error.TooManyPskIdentities, .description = .handshake_failure },
        .{ .err = error.UnsupportedKeyShare, .description = .handshake_failure },
        .{ .err = error.KeyExchangePolicyRejected, .description = .handshake_failure },
        .{ .err = error.NoCommonSignatureScheme, .description = .handshake_failure },
        .{ .err = error.NoApplicationProtocol, .description = .no_application_protocol },
        .{ .err = error.DuplicateExtension, .description = .illegal_parameter },
        .{ .err = error.DuplicateKeyShare, .description = .illegal_parameter },
        .{ .err = error.InvalidCompressionMethod, .description = .illegal_parameter },
        .{ .err = error.InvalidSessionIdEcho, .description = .illegal_parameter },
        .{ .err = error.UnexpectedCertificateRequestContext, .description = .illegal_parameter },
        .{ .err = error.UnexpectedExtension, .description = .illegal_parameter },
        .{ .err = error.IllegalParameter, .description = .illegal_parameter },
        .{ .err = error.IdentityElement, .description = .illegal_parameter },
        .{ .err = error.MalformedKeyShare, .description = .illegal_parameter },
        .{ .err = error.RecordSizeLimitTooSmall, .description = .illegal_parameter },
        .{ .err = error.RecordSizeLimitTooLarge, .description = .illegal_parameter },
        .{ .err = error.UnofferedAlpnProtocol, .description = .illegal_parameter },
        .{ .err = error.UnsupportedKeyShareGroup, .description = .illegal_parameter },
        .{ .err = error.UnsupportedSignatureScheme, .description = .illegal_parameter },
        .{ .err = error.SignatureSchemeNotOffered, .description = .illegal_parameter },
    };
    for (cases) |case| try testing.expectEqual(case.description, alertForError(case.err).?);
}

// RFC 8446 §6.2 — the errors that used to fall through to `internal_error`
// now each name what the peer did. #171.
test "alertForError: previously unnamed failures map by fault" {
    const cases = [_]struct {
        err: HandshakeError,
        description: Description,
    }{
        // "An unexpected handshake message ... or a record with an incorrect
        // content type was received."
        .{ .err = error.HelloRetryRequest, .description = .unexpected_message },
        .{ .err = error.NotHelloRetryRequest, .description = .unexpected_message },
        .{ .err = error.UnexpectedContentType, .description = .unexpected_message },
        .{ .err = error.TooManyKeyUpdates, .description = .unexpected_message },
        .{ .err = error.TooManyNewSessionTickets, .description = .unexpected_message },
        // "A message could not be decoded because some field was out of the
        // specified range." One ALPN name per side, non-empty (RFC 7301 §3.1).
        .{ .err = error.EmptyAlpnProtocol, .description = .decode_error },
        .{ .err = error.TooManyAlpnProtocols, .description = .decode_error },
        // "A certificate was corrupt": an oversized chain and a repeated
        // extension both describe a certificate we refuse to accept.
        .{ .err = error.CertificateChainTooLong, .description = .bad_certificate },
        .{ .err = error.CertificateHasDuplicateExtension, .description = .bad_certificate },
        // "A certificate signature that did not verify" is decrypt_error by
        // name in §6.2, not bad_certificate.
        .{ .err = error.CertificateSignatureInvalid, .description = .decrypt_error },
        .{
            .err = error.CertificateSignatureUnsupportedBitCount,
            .description = .unsupported_certificate,
        },
        .{
            .err = error.CertificateSignatureNamedCurveUnsupported,
            .description = .unsupported_certificate,
        },
        // The server asked for a group we do not implement, which is the same
        // inconsistency as UnsupportedKeyShareGroup.
        .{ .err = error.UnsupportedGroup, .description = .illegal_parameter },
        // Ours, deliberately: a short buffer, a caller's own option, or a
        // backend capability the build does not have.
        .{ .err = error.BufferTooShort, .description = .internal_error },
        .{ .err = error.HandshakeBufferTooShort, .description = .internal_error },
        .{ .err = error.ClientCertificateTooLarge, .description = .internal_error },
        .{ .err = error.InvalidServerName, .description = .internal_error },
        .{ .err = error.ServerNameTooLong, .description = .internal_error },
        .{ .err = error.IdentityTooLong, .description = .internal_error },
        .{ .err = error.InvalidBinderLength, .description = .internal_error },
        .{ .err = error.TooManyAlpnBytes, .description = .internal_error },
        .{ .err = error.AlpnProtocolTooLong, .description = .internal_error },
        .{ .err = error.MissingServerCredentials, .description = .internal_error },
        .{ .err = error.DeterministicNonceUnsupported, .description = .internal_error },
        .{ .err = error.InvalidHybridPolicy, .description = .internal_error },
        .{ .err = error.InvalidClassicalPolicy, .description = .internal_error },
        .{ .err = error.InvalidKemPolicy, .description = .internal_error },
        .{ .err = error.KemGroupUnavailable, .description = .internal_error },
        .{ .err = error.ClassicalKeyExchangeRejected, .description = .handshake_failure },
        .{ .err = error.HybridGroupUnavailable, .description = .internal_error },
        .{ .err = error.ClassicalGroupUnavailable, .description = .internal_error },
        .{ .err = error.MissingP384KeyPair, .description = .internal_error },
    };
    for (cases) |case| try testing.expectEqual(case.description, alertForError(case.err).?);
}

// RFC 8446 §6 — provider failures are local errors, not peer input errors.
test "alertForError: provider failure maps to internal_error" {
    try testing.expectEqual(.internal_error, alertForError(error.LibcryptoFailed).?);
}

// RFC 8446 §4.2.7, §6.2 — a legal ClientHello that meets no configured
// key-exchange group fails the handshake rather than blaming malformed input.
test "alertForError: key exchange policy rejection maps to handshake_failure" {
    try testing.expectEqual(
        .handshake_failure,
        alertForError(error.KeyExchangePolicyRejected).?,
    );
}

// RFC 8446 §6.2 — the peer already told us why it stopped. Sending our own
// alert, especially `internal_error`, blames the wrong side.
test "alertForError: a peer alert maps to no alert" {
    try testing.expectEqual(@as(?Description, null), alertForError(error.PeerAlert));
}
