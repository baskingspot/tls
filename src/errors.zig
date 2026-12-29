//! Coarse classification of the handshake engines' error sets.
//!
//! The engines return ~90 distinct errors between them. Integrations need a
//! handful of buckets a caller can act on, and every integration needs the same
//! ones, so the table lives here rather than being copied per wrapper: one
//! exhaustive switch, one compile-time gate, N thin projections.
//!
//! This is pure logic over `ClientHandshake`/`ServerHandshake` error sets.
//! No allocation, no I/O.
//!
//! Alert selection is deliberately NOT here: `alert.alertForError` is the
//! canonical per-error RFC 8446 table, and a coarse class bucket cannot
//! represent it — one `certificate` failure can warrant `unknown_ca`,
//! `certificate_expired`, or `bad_certificate` depending on which check
//! failed. Integrations project errors through `classify` and alerts through
//! `alert.alertForError`.

const std = @import("std");
const testing = std.testing;

const alert = @import("alert.zig");
const ClientHandshake = @import("ClientHandshake.zig");
const ServerHandshake = @import("ServerHandshake.zig");

/// Every error either handshake role can produce. Used as one classification
/// domain so the table below is written once instead of per role.
pub const HandshakeError = ClientHandshake.StartError ||
    ClientHandshake.HandleError ||
    ServerHandshake.HandleError ||
    ServerFlightError;

pub const ServerFlightError = switch (@typeInfo(
    @typeInfo(@TypeOf(ServerHandshake.sendServerFlightBuffered)).@"fn".return_type.?,
)) {
    .error_union => |u| u.error_set,
    else => @compileError("sendServerFlightBuffered no longer returns an error union"),
};

/// Coarse failure class. Public error sets are thin projections of this.
pub const Class = enum {
    /// Peer certificate chain / hostname / signature did not authenticate.
    certificate,
    /// AEAD tag, Finished MAC, or PSK binder mismatch.
    decrypt,
    /// Peer sent a fatal alert.
    alert,
    /// Peer sent something malformed, unexpected, or forbidden.
    protocol,
    /// Peer record exceeded the RFC 8446 §5.1 limit.
    record_overflow,
    /// Our configured buffers were too small — including undersized
    /// client-certificate retention storage (`ClientCertificateTooLarge`: the
    /// leaf DER was verified fine, only the caller's buffer cannot hold it).
    buffer,
    /// Caller-supplied options were unusable, or the peer met no configured
    /// policy. The two need different handling: a policy refusal
    /// (`KeyExchangePolicyRejected`, `ClassicalKeyExchangeRejected`) is a peer
    /// mismatch, not a misconfiguration. Branch on the error name.
    options,
    /// Our fault: backend failure, counter overflow, broken invariant.
    internal,
    /// ALPN offered by both sides with no overlap (server only).
    no_alpn,
    /// No cipher suite overlap (server only).
    unsupported_suite,
    /// Server credentials missing or unusable (server only).
    missing_credentials,
    /// Client certificate required or unsupported by policy (server only).
    /// An oversized-but-verified leaf is `.buffer`, not here: the failure is
    /// the caller's retention storage, not the peer's certificate.
    client_certificate,
};

/// Classify one core handshake error.
///
/// Deliberately exhaustive: no `else`. Adding a variant to any core handshake
/// error set is a compile error here until someone decides which coarse class
/// the new failure belongs to. That decision is security-relevant — silently
/// reporting a certificate failure as a generic protocol error is exactly the
/// bug this shape prevents — so it does not get a default.
pub fn classify(err: HandshakeError) Class {
    return switch (err) {
        // ── Peer certificate did not authenticate ──
        error.CertificateChainTooLong,
        error.CertificateExpired,
        error.CertificateExtendedKeyUsageRejected,
        error.CertificateFieldHasInvalidLength,
        error.CertificateFieldHasWrongDataType,
        error.CertificateHasDuplicateExtension,
        error.CertificateHasInvalidBitString,
        error.CertificateHasUnrecognizedObjectId,
        error.CertificateLeafPolicyRejected,
        error.CertificateHostMismatch,
        error.CertificateIssuerMismatch,
        error.CertificateIssuerNotCa,
        error.CertificateIssuerNotFound,
        error.CertificateKeyTooLarge,
        error.CertificateKeyUsageRejected,
        error.CertificateNameConstraintUnsupported,
        error.CertificateNameConstraintViolation,
        error.CertificateNotYetValid,
        error.CertificatePathLengthExceeded,
        error.CertificatePublicKeyInvalid,
        error.CertificateSignatureAlgorithmMismatch,
        error.CertificateSignatureAlgorithmRejected,
        error.CertificateSignatureAlgorithmUnsupported,
        error.CertificateSignatureInvalid,
        error.CertificateSignatureInvalidLength,
        error.CertificateSignatureNamedCurveUnsupported,
        error.CertificateSignatureUnsupportedBitCount,
        error.CertificateTimeInvalid,
        error.CertificateUnsupportedCriticalExtension,
        error.EmptyCertificateList,
        error.InvalidEncoding,
        error.MissingTrustAnchor,
        error.SignatureVerificationFailed,
        error.UnsupportedCertificateVersion,
        error.UnsupportedSignatureScheme,
        => .certificate,

        // ── Cryptographic proof failed ──
        // RFC 8446 §4.2.11.2 (PSK binder), §4.4.4 (Finished), §5.2 (record AEAD).
        error.AuthenticationFailed,
        error.EarlyDataSkipLimitExceeded,
        error.InvalidPskBinder,
        error.InvalidVerifyData,
        => .decrypt,

        error.PeerAlert => .alert,

        // ── Peer protocol violations ──
        error.DuplicateExtension,
        error.DuplicateKeyShare,
        error.EmptyTicket,
        error.HelloRetryRequest,
        error.IdentityElement,
        error.IllegalParameter,
        error.IncompleteRecord,
        error.InvalidAlertLength,
        error.InvalidCompressionMethod,
        error.InvalidEnumTag,
        error.InvalidExtensionLength,
        error.InvalidHandshakeLength,
        error.InvalidHandshakeType,
        error.WrongLevel,
        error.GroupNotOffered,
        error.InvalidInnerPlaintext,
        error.InvalidSessionIdEcho,
        error.InvalidVectorLength,
        error.MalformedKeyShare,
        error.MissingExtension,
        error.MissingSignatureAlgorithmsExtension,
        error.NoCommonSignatureScheme,
        error.NotHelloRetryRequest,
        error.RecordTooShort,
        error.RecordSizeLimitTooSmall,
        error.RecordSizeLimitTooLarge,
        error.SignatureSchemeNotOffered,
        error.TooManyKeyUpdates,
        error.TooManyNewSessionTickets,
        error.UnexpectedCertificateRequestContext,
        error.UnexpectedContentType,
        error.UnexpectedEof,
        error.UnexpectedExtension,
        // RFC 8446 §6.2 — the peer omitted an extension the handshake required.
        error.MissingRequiredExtension,
        error.UnexpectedMessage,
        error.UnexpectedRecord,
        error.UnofferedAlpnProtocol,
        error.UnsupportedExtension,
        error.UnsupportedGroup,
        error.UnsupportedKeyShare,
        error.UnsupportedKeyShareGroup,
        error.UnsupportedTlsVersion,
        => .protocol,

        error.RecordTooLarge => .record_overflow,

        error.BufferTooShort,
        error.ClientCertificateTooLarge,
        error.HandshakeBufferTooShort,
        // A protocol-legal ClientHello offered more PSK identities than the
        // engine's fixed-capacity HelloRetryRequest retention can hold: the
        // peer did nothing wrong, our retention storage is the limit.
        error.TooManyPskIdentities,
        error.PeerShareStorageTooSmall,
        => .buffer,

        // ── Caller-supplied options ──
        // DeterministicNonceUnsupported is the caller requesting RFC 6979
        // for a non-ECDSA scheme — an unusable option, not a backend
        // malfunction. Classifying it `.internal` would blame libcrypto.
        error.AlpnProtocolTooLong,
        // The caller's strict key-exchange policy rejected the peer's groups;
        // the option was usable, the peer did not meet it.
        error.ClassicalKeyExchangeRejected,
        error.KeyExchangePolicyRejected,
        error.DeterministicNonceUnsupported,
        error.EmptyAlpnProtocol,
        error.EmptyCipherSuites,
        error.EmptyAdvertisedGroups,
        error.EmptyKeyShareGroups,
        error.HybridGroupUnavailable,
        error.UnsupportedPrimitive,
        error.IdentityTooLong,
        error.EmptyIdentity,
        error.PskTooShort,
        error.PskTooLong,
        error.TicketServerNameMismatch,
        error.InvalidBinderLength,
        error.ClientHelloTooLarge,
        error.EmptyCertificateChain,
        error.InvalidCertificate,
        error.InvalidHybridPolicy,
        error.InvalidClassicalPolicy,
        error.InvalidKemPolicy,
        error.ClassicalGroupUnavailable,
        error.KemGroupUnavailable,
        error.InvalidServerName,
        error.MissingP384KeyPair,
        error.MissingKeyPairs,
        error.HybridServerUnsupported,
        error.TicketLifetimeTooLong,
        error.TicketNonceTooLong,
        error.TicketTooLong,
        error.TicketTooLarge,
        error.ServerNameTooLong,
        error.TooManyAlpnBytes,
        error.TooManyAlpnProtocols,
        error.UnsupportedCertificateSignatureAlgorithm,
        => .options,

        // ── Our side ──
        error.AeadEncryptFailed,
        error.QueueFull,
        error.NoPeerSharesRetained,
        error.AeadSetupFailed,
        // Our sink for peer extensions was sized too small.
        error.ExtensionSinkFull,
        // The bare-message path cannot carry 0-RTT yet. Local gap, not a peer
        // fault, so it classifies as ours rather than as `protocol`.
        error.EarlyDataUnsupported,
        // Caller-supplied extension the engine reserves or repeats. The
        // malformed-wire `DuplicateExtension` is separate and stays `protocol`.
        error.ReservedExtension,
        error.ExtensionTooLong,
        // RFC 8446 §5.5 — local TX application-data usage limit; the caller
        // recovers with KeyUpdate. RX no longer enforces the peer's limit.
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
        => .internal,

        error.NoApplicationProtocol => .no_alpn,
        error.UnsupportedCipherSuite => .unsupported_suite,
        error.MissingServerCredentials => .missing_credentials,

        error.ClientCertificateRequired,
        error.UnsupportedClientCertificate,
        => .client_certificate,
    };
}

// The table is exhaustive by construction: adding a variant to any core
// handshake error set fails to compile here until it is classified. These cases
// pin the classifications that are security-relevant to get right.
test "classify: bounded PSK identity admission is a buffer-class limit" {
    // Not .protocol: the ClientHello is legal; the engine's fixed retention
    // capacity is what failed.
    try testing.expectEqual(Class.buffer, classify(error.TooManyPskIdentities));
}

test "classify: certificate failures never fall into a generic bucket" {
    try testing.expectEqual(Class.certificate, classify(error.CertificateLeafPolicyRejected));
    try testing.expectEqual(Class.certificate, classify(error.CertificateHostMismatch));
    try testing.expectEqual(Class.certificate, classify(error.CertificateExpired));
    try testing.expectEqual(Class.certificate, classify(error.MissingTrustAnchor));
    try testing.expectEqual(Class.certificate, classify(error.SignatureVerificationFailed));
}

// RFC 8446 §4.4.4 (Finished) and §5.2 (record AEAD) failures are the peer
// failing to prove key possession, not malformed input.
test "classify: authentication failures are their own class" {
    try testing.expectEqual(Class.decrypt, classify(error.InvalidVerifyData));
    try testing.expectEqual(Class.decrypt, classify(error.AuthenticationFailed));
}

test "classify: remaining buckets" {
    try testing.expectEqual(Class.alert, classify(error.PeerAlert));
    try testing.expectEqual(Class.protocol, classify(error.IllegalParameter));
    try testing.expectEqual(Class.protocol, classify(error.UnsupportedGroup));
    try testing.expectEqual(Class.protocol, classify(error.NoCommonSignatureScheme));
    try testing.expectEqual(Class.record_overflow, classify(error.RecordTooLarge));
    try testing.expectEqual(Class.buffer, classify(error.HandshakeBufferTooShort));
    // A verified client leaf that cannot fit the caller's retention storage is
    // a sizing fault, not a rejected certificate.
    try testing.expectEqual(Class.buffer, classify(error.ClientCertificateTooLarge));
    try testing.expectEqual(Class.options, classify(error.AlpnProtocolTooLong));
    try testing.expectEqual(Class.options, classify(error.DeterministicNonceUnsupported));
    try testing.expectEqual(Class.options, classify(error.InvalidBinderLength));
    try testing.expectEqual(Class.options, classify(error.InvalidHybridPolicy));
    try testing.expectEqual(Class.options, classify(error.InvalidClassicalPolicy));
    try testing.expectEqual(Class.options, classify(error.InvalidKemPolicy));
    try testing.expectEqual(Class.options, classify(error.ClassicalGroupUnavailable));
    try testing.expectEqual(Class.options, classify(error.KemGroupUnavailable));
    try testing.expectEqual(Class.options, classify(error.InvalidServerName));
    try testing.expectEqual(Class.options, classify(error.HybridGroupUnavailable));
    try testing.expectEqual(Class.options, classify(error.ClassicalKeyExchangeRejected));
    try testing.expectEqual(Class.options, classify(error.KeyExchangePolicyRejected));
    try testing.expectEqual(Class.options, classify(error.MissingP384KeyPair));
    try testing.expectEqual(Class.internal, classify(error.LibcryptoFailed));
    try testing.expectEqual(Class.no_alpn, classify(error.NoApplicationProtocol));
    try testing.expectEqual(Class.unsupported_suite, classify(error.UnsupportedCipherSuite));
    try testing.expectEqual(Class.missing_credentials, classify(error.MissingServerCredentials));
    try testing.expectEqual(Class.client_certificate, classify(error.ClientCertificateRequired));
}

// A new error must not ship without deciding what the peer is told about it.
// That decision lives in `alert.alertForHandshakeError`, whose switch is
// exhaustive over this closed set with no `else` arm, so a new member does not
// compile until it has its own arm and its own reason.
//
// This test pins the half the compiler cannot check: that the answer matches
// who is at fault. Our own failures must not be reported as the peer's, and a
// peer-caused failure must never be left in the generic bucket.
//
// `error.EarlyDataUnsupported` is why this exists: it was briefly classified
// `protocol` and therefore mapped to `unexpected_message`, which would have
// told a peer its legal 0-RTT handshake was a protocol violation.
test "every handshake error maps to an alert that matches the fault" {
    @setEvalBranchQuota(200_000);
    const member_names = comptime @typeInfo(HandshakeError).error_set.error_names orelse
        @compileError("HandshakeError must be a closed error set");
    // A closed but memberless set would make the loop below vacuous.
    if (member_names.len == 0)
        @compileError("HandshakeError must not be empty");
    inline for (member_names) |member| {
        const err = @field(HandshakeError, member);
        const class = classify(err);
        const description = alert.alertForHandshakeError(err);
        // Classes that describe our side of the connection: a local buffer, a
        // caller's option, or credentials the caller owes us.
        const ours = switch (class) {
            .internal, .buffer, .options, .missing_credentials => true,
            else => false,
        };

        if (description == null) {
            // Nothing to send: the peer already explained itself.
            try testing.expectEqual(HandshakeError.PeerAlert, err);
        } else if (class == .internal) {
            // Ours by classification: the peer must not be blamed for it.
            try testing.expectEqual(alert.Description.internal_error, description.?);
        } else if (!ours) {
            // The peer caused it, so it gets a specific answer.
            try testing.expect(description.? != .internal_error);
        }
    }
}
