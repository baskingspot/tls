//! TLS 1.3 in Zig: a sans-I/O engine over caller-owned buffers, with
//! blocking, nonblocking, and kTLS integrations.

const backend = @import("crypto");
const stdx = @import("stdx");

pub const Array = stdx.mem.Array;

pub const aead = @import("aead.zig");
pub const alert = @import("alert.zig");
pub const AlpnError = @import("alpn.zig").Error;
pub const AlpnProtocols = @import("alpn.zig").Protocols;
pub const capabilities = @import("capabilities.zig");
pub const certificate = @import("certificate.zig");
pub const certificate_chain = @import("certificate_chain.zig");
pub const CertificateChain = certificate_chain.CertificateChain;
/// The bounds-checked X.509 parser used by the handshake.
pub const Certificate = @import("certificate_parser.zig");
/// RFC 8446 Appendix B.4
pub const CipherSuite = @import("cipher_suite.zig").CipherSuite;
pub const client_hello = @import("client_hello.zig");
pub const ClientHandshake = @import("ClientHandshake.zig");
pub const CompressionMethod = @import("compression_method.zig").CompressionMethod;
/// Bounds-checked DER envelope validation, for callers that hand
/// certificates to std's `Certificate.Bundle`.
pub const der = @import("der.zig");
/// Coarse classification of the handshake error sets, shared by every
/// integration so there is one exhaustive table rather than one per wrapper.
pub const errors = @import("errors.zig");
/// The compact post-handshake client engine, constructed only by
/// `ClientHandshake.extractEstablished` (#271).
pub const EstablishedClientSession = @import("EstablishedClientSession.zig");
/// The compact post-handshake server engine, constructed only by
/// `ServerHandshake.extractEstablished` (#115).
pub const EstablishedSession = @import("EstablishedSession.zig");
pub const extension_type = @import("extension_type.zig");
pub const ExtensionType = @import("extension_type.zig").ExtensionType;
pub const frame = @import("frame.zig");
/// The connected record-path core shared by both handshake roles and the
/// extracted `EstablishedSession`: the connected event shapes (`Event`,
/// `ReceiveEvent`, `KeyUpdateEvent`), the shared error sets, and the
/// record/KeyUpdate/alert helpers behind every connected entry point.
pub const handshake = @import("handshake.zig");
pub const handshake_core = @import("handshake_core.zig");
/// Caller-owned ephemeral keypairs. `handshake_core.Client.useKeypairs`,
/// `startEncoded`, and `handshake_core.Server.useKeypairs` take this type.
pub const KeyPairs = @import("handshake_key_pairs.zig").KeyPairs;
pub const hkdf = @import("hkdf.zig");
pub const ExportError = hkdf.ExportError;
pub const io = @import("io.zig");
pub const kex = @import("kex.zig");
/// The two NIST curves, one shared implementation in `ec_kex.zig`.
pub const p256 = kex.p256;
pub const p384 = kex.p384;
pub const ktls = @import("ktls.zig");
pub const level = @import("level.zig");
pub const mlkem = @import("mlkem.zig");
pub const Outbox = @import("Outbox.zig");
pub const ProtocolVersion = @import("protocol_version.zig").ProtocolVersion;
/// RFC 8446 §4.1.2 — ClientHello random bytes.
pub const Random = @import("random.zig").Random;
pub const RecordBuffer = @import("RecordBuffer.zig");
pub const RecordLayer = @import("RecordLayer.zig");
pub const server_hello = @import("server_hello.zig");
pub const ServerHandshake = @import("ServerHandshake.zig");
pub const signature = @import("signature.zig");
pub const SignatureScheme = @import("signature_scheme.zig").SignatureScheme;
/// Allocation-free stateless session ticket sealing, opening, and key rotation.
pub const ticket = @import("ticket.zig");
/// Optional retention of TLS 1.3 traffic secrets (RFC 8446 §7.1).
pub const traffic_secrets = @import("traffic_secrets.zig");
pub const x25519 = @import("x25519.zig");

/// Pay for lazy provider RNG setup at startup rather than on the first
/// handshake that needs it. Native does nothing. A provider that reports
/// failure returns `error.LibcryptoFailed` through this call.
pub fn warmCrypto() error{LibcryptoFailed}!void {
    return backend.rng.warm();
}
