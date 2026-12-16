//! TLS 1.3 EncryptedExtensions handshake message parsing.
//!
//! RFC 8446 §4.3.1

const std = @import("std");
const mem = std.mem;
const testing = std.testing;

const extension_type = @import("extension_type.zig");
const ExtensionType = extension_type.ExtensionType;
const OfferedExtensions = extension_type.OfferedExtensions;
const frame = @import("frame.zig");
const fuzz_compat = @import("fuzz_compat.zig");
const handshake = @import("handshake.zig");
const memx = @import("memx.zig");
const wire = @import("wire.zig");

/// Caller-offered extensions used by `parse` to validate EncryptedExtensions
/// responses. Defaults to empty (no tracked extensions offered).
// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one knob
pub const Options = struct {
    offered_extensions: OfferedExtensions = .empty,
    /// Extension types the caller allows and wants the bytes for. A type the
    /// engine does not handle and that is not listed here is
    /// `error.UnsupportedExtension`. Caller-supplied extensions are opaque to
    /// tls; a protocol built on it owns the meaning (RFC 8446 §4.2).
    allowed_extensions: []const extension_type.ExtraExtension = &.{},
    /// Caller storage for the allowed extensions the peer sent. Slices in the
    /// result borrow the input message.
    received: ?*ExtensionSink = null,
    /// Types that must appear. A missing one fails with
    /// `error.MissingRequiredExtension` and writes the type to `missing_out`.
    required_extensions: []const u16 = &.{},
    /// Receives the extension type that was required and absent.
    missing_out: ?*u16 = null,
};

/// Caller-owned slots for the allowed extensions the peer sent.
pub const ExtensionSink = extension_type.ExtensionSink;

pub const ParseError = error{
    UnexpectedEof,
    InvalidHandshakeType,
    InvalidHandshakeLength,
    InvalidExtensionLength,
    UnexpectedExtension,
    UnsupportedExtension,
    DuplicateExtension,
    EmptyAlpnProtocol,
    TooManyAlpnProtocols,
    UnofferedAlpnProtocol,
    /// A required extension was absent; `Options.missing_out` names it.
    MissingRequiredExtension,
    /// `Options.received` had no slot left.
    ExtensionSinkFull,
    /// RFC 8449 §4 — TLS 1.3 accepts RecordSizeLimit in 64..2^14+1.
    RecordSizeLimitTooSmall,
    RecordSizeLimitTooLarge,
};

pub const Parsed = struct {
    /// These ALPN bytes borrow storage from the input message.
    alpn_protocol: ?[]const u8,
    /// RFC 8449 §4 — the server's advertised TLSInnerPlaintext receive limit.
    record_size_limit: ?u16,
    /// RFC 8446 §4.2.10 — true when the server included early_data in EE,
    /// signaling 0-RTT acceptance. The client uses this to decide whether
    /// to send EndOfEarlyData (§4.5).
    early_data_accepted: bool,

    /// Caller-supplied extensions the peer sent, in wire order, borrowing the
    /// input message. Empty unless `Options.received` was provided.
    extensions: []const extension_type.ExtraExtension,

    /// No ALPN selected and no early-data acceptance.
    pub fn empty() Parsed {
        return .{
            .alpn_protocol = null,
            .record_size_limit = null,
            .early_data_accepted = false,
            .extensions = &.{},
        };
    }
};

pub const EncodeError = error{
    BufferTooShort,
    EmptyAlpnProtocol,
    AlpnProtocolTooLong,
    RecordSizeLimitTooSmall,
    RecordSizeLimitTooLarge,
};

fn validateRecordSizeLimit(limit: ?u16) EncodeError!void {
    const value = limit orelse return;
    if (value < 64) return error.RecordSizeLimitTooSmall;
    if (value > frame.max_plaintext_len + 1) return error.RecordSizeLimitTooLarge;
}

/// RFC 8446 §4.3.1, §4.2.10 — `early_data_accepted` emits the empty
/// early_data extension when the server accepted 0-RTT.
pub fn encodedLen(
    alpn_protocol: ?[]const u8,
    early_data_accepted: bool,
    record_size_limit: ?u16,
) usize {
    const alpn_len: usize = if (alpn_protocol) |p| 4 + 2 + 1 + p.len else 0;
    const early_len: usize = if (early_data_accepted) 4 else 0;
    const limit_len: usize = if (record_size_limit != null) 6 else 0;
    return 4 + 2 + alpn_len + early_len + limit_len;
}

/// Encode EncryptedExtensions. The engine emits ALPN and early_data itself;
/// anything else comes from `encodeWithExtensions`.
/// RFC 8446 §4.3.1, §4.2.10, RFC 7301 §3.2.
pub fn encode(
    out: []u8,
    alpn_protocol: ?[]const u8,
    early_data_accepted: bool,
    record_size_limit: ?u16,
) EncodeError![]const u8 {
    if (alpn_protocol) |p| {
        if (p.len == 0) return error.EmptyAlpnProtocol;
        if (p.len > 255) return error.AlpnProtocolTooLong;
    }
    try validateRecordSizeLimit(record_size_limit);
    const len = encodedLen(alpn_protocol, early_data_accepted, record_size_limit);
    if (out.len < len) return error.BufferTooShort;

    var w: wire.Writer = .init(out);
    w.appendAssumeCapacity(handshake.Type, .encrypted_extensions);
    w.appendAssumeCapacity(u24, @intCast(len - 4));
    w.appendAssumeCapacity(u16, @intCast(len - 6));
    if (alpn_protocol) |p| {
        w.appendAssumeCapacity(ExtensionType, .alpn);
        w.appendAssumeCapacity(u16, @intCast(2 + 1 + p.len));
        w.appendAssumeCapacity(u16, @intCast(1 + p.len));
        w.appendAssumeCapacity(u8, @intCast(p.len));
        w.appendSliceAssumeCapacity(p);
    }
    // RFC 8446 §4.2.10 — empty early_data extension signals 0-RTT acceptance.
    if (early_data_accepted) {
        w.appendAssumeCapacity(ExtensionType, .early_data);
        w.appendAssumeCapacity(u16, 0);
    }
    writeRecordSizeLimit(&w, record_size_limit);
    return w.buffered();
}

fn writeRecordSizeLimit(w: *wire.Writer, record_size_limit: ?u16) void {
    const limit = record_size_limit orelse return;
    w.appendAssumeCapacity(ExtensionType, .record_size_limit);
    w.appendAssumeCapacity(u16, 2);
    w.appendAssumeCapacity(u16, limit);
}

/// Encode EncryptedExtensions with caller-supplied extensions appended after
/// the built-in ones. A type the engine emits itself is reserved. RFC 8446
/// §4.2, §4.3.1.
pub fn encodeWithExtensions(
    out: []u8,
    alpn_protocol: ?[]const u8,
    early_data_accepted: bool,
    record_size_limit: ?u16,
    extras: []const extension_type.ExtraExtension,
) (EncodeError || extension_type.ExtraExtensionError)![]const u8 {
    if (alpn_protocol) |p| {
        if (p.len == 0) return error.EmptyAlpnProtocol;
        if (p.len > 255) return error.AlpnProtocolTooLong;
    }
    try validateRecordSizeLimit(record_size_limit);
    for (extras) |extra| {
        if (extra.data.len > std.math.maxInt(u16)) return error.ExtensionTooLong;
        // The engine owns every built-in type, whether this message emits it.
        if (extra.extension_type == @backingInt(ExtensionType.alpn) or
            extra.extension_type == @backingInt(ExtensionType.early_data) or
            extra.extension_type == @backingInt(ExtensionType.record_size_limit))
            return error.ReservedExtension;
    }
    const base = encodedLen(alpn_protocol, early_data_accepted, record_size_limit);
    const extra_len = try extension_type.extraExtensionsLen(extras);
    const len = base + extra_len;
    if (out.len < len) return error.BufferTooShort;

    var w: wire.Writer = .init(out);
    w.appendAssumeCapacity(handshake.Type, .encrypted_extensions);
    w.appendAssumeCapacity(u24, @intCast(len - 4));
    w.appendAssumeCapacity(u16, @intCast(len - 6));
    if (alpn_protocol) |p| {
        w.appendAssumeCapacity(ExtensionType, .alpn);
        w.appendAssumeCapacity(u16, @intCast(2 + 1 + p.len));
        w.appendAssumeCapacity(u16, @intCast(1 + p.len));
        w.appendAssumeCapacity(u8, @intCast(p.len));
        w.appendSliceAssumeCapacity(p);
    }
    if (early_data_accepted) {
        w.appendAssumeCapacity(ExtensionType, .early_data);
        w.appendAssumeCapacity(u16, 0);
    }
    writeRecordSizeLimit(&w, record_size_limit);
    for (extras) |extra| {
        w.appendAssumeCapacity(u16, extra.extension_type);
        w.appendAssumeCapacity(u16, @intCast(extra.data.len));
        w.appendSliceAssumeCapacity(extra.data);
    }
    return w.buffered();
}

/// Parse an EncryptedExtensions handshake message.
///
/// `offered_alpn` is the slice of ALPN protocols the client advertised; pass
/// `&.{}` if ALPN was not offered. `opts` carries the offered-extension set;
/// see `Options`.
///
/// All recognised extensions that do not belong in EncryptedExtensions map to
/// `UnexpectedExtension`.  Unknown extension types and recognised-but-unoffered
/// extensions (ALPN without offered protocols, server_name without an offered
/// SNI extension, record_size_limit without an offered record_size_limit) map to
/// `UnsupportedExtension`.  GREASE values map to `UnexpectedExtension` per
/// RFC 8701 §3.1.
///
/// RFC 8446 §4.3.1, RFC 7301 §3.2, RFC 6066 §3, RFC 8449 §4, RFC 8701 §3.1.
pub fn parse(msg: []const u8, offered_alpn: []const []const u8, opts: Options) ParseError!Parsed {
    if (msg.len < 6) return error.UnexpectedEof;

    var r: wire.Reader = .init(msg);
    const handshake_type = r.assumeRead(handshake.Type);
    if (handshake_type != .encrypted_extensions) return error.InvalidHandshakeType;
    const body_len = r.assumeRead(u24);
    if (body_len != msg.len - 4) return error.InvalidHandshakeLength;

    if (body_len < 2) return error.InvalidHandshakeLength;
    const extensions_len = r.assumeRead(u16);
    if (extensions_len != body_len - 2) return error.InvalidExtensionLength;
    const extensions_end = r.end + extensions_len;
    try extension_type.rejectDuplicateExtensions(msg[r.end..extensions_end]);

    var result: Parsed = .empty();
    while (r.end < extensions_end) {
        if (extensions_end - r.end < 4) return error.InvalidExtensionLength;
        const ext_type = r.assumeRead(ExtensionType);
        const ext_len = r.assumeRead(u16);
        if (r.end + ext_len > extensions_end) return error.InvalidExtensionLength;
        const ext = r.assumeReadSlice(ext_len);

        if (ext_type.isGrease()) return error.UnexpectedExtension;
        switch (ext_type) {
            .alpn => {
                if (result.alpn_protocol != null) return error.DuplicateExtension;
                result.alpn_protocol = try parseAlpn(ext, offered_alpn);
            },
            // RFC 6066 §3 — server_name is permitted in EncryptedExtensions
            // only when the client offered SNI; the acknowledgment MUST carry
            // empty extension_data (zero-length server_name_list).
            .server_name => {
                if (!opts.offered_extensions.contains(.server_name))
                    return error.UnsupportedExtension;
                // RFC 6066 §3: "extension_data" of the server acknowledgment
                // SHALL be empty (ext.len == 0 means zero-byte extension_data).
                if (ext.len != 0) return error.InvalidExtensionLength;
            },
            // RFC 8446 §4.2.7 — supported_groups is explicitly permitted in
            // EncryptedExtensions; the client MUST NOT act on it until after
            // the handshake completes (it is advisory for future sessions).
            .supported_groups => {},
            // RFC 8449 §4 — record_size_limit is permitted in EncryptedExtensions
            // only when the client offered it; reject otherwise per RFC 8446 §4.2.
            .record_size_limit => {
                if (!opts.offered_extensions.contains(.record_size_limit))
                    return error.UnsupportedExtension;
                if (ext.len != 2) return error.InvalidExtensionLength;
                const limit = memx.readInt(u16, ext[0..2]);
                if (limit < 64) return error.RecordSizeLimitTooSmall;
                if (limit > frame.max_plaintext_len + 1)
                    return error.RecordSizeLimitTooLarge;
                result.record_size_limit = limit;
            },
            // RFC 8446 §4.2.10 — early_data in EncryptedExtensions signals the
            // server accepts 0-RTT. Empty ext_data. Only valid when the client
            // offered early_data.
            .early_data => {
                if (!opts.offered_extensions.contains(.early_data))
                    return error.UnsupportedExtension;
                if (ext.len != 0) return error.InvalidExtensionLength;
                result.early_data_accepted = true;
            },
            // RFC 8446 §4.2 — recognized extensions sent in a message where
            // they are not specified are semantic errors, not ignorable grease.
            .status_request,
            .signature_algorithms,
            .heartbeat,
            .padding,
            .pre_shared_key,
            .status_request_v2,
            .signed_certificate_timestamp,
            .supported_versions,
            .cookie,
            .psk_key_exchange_modes,
            .certificate_authorities,
            .oid_filters,
            .post_handshake_auth,
            .signature_algorithms_cert,
            .key_share,
            => return error.UnexpectedExtension,
            // RFC 8446 §4.2 — the server MUST NOT send extensions the client
            // did not offer; abort with unsupported_extension. A caller that
            // listed the type asked to receive it verbatim instead.
            else => {
                const value = @backingInt(ext_type);
                var allowed = false;
                for (opts.allowed_extensions) |candidate| {
                    if (candidate.extension_type == value) allowed = true;
                }
                if (!allowed) return error.UnsupportedExtension;
                if (opts.received) |sink| {
                    if (!sink.append(.{
                        .extension_type = value,
                        .data = ext,
                    })) return error.ExtensionSinkFull;
                }
                if (result.extensions.len == 0 and opts.received != null)
                    result.extensions = opts.received.?.slice();
            },
        }
    }
    if (opts.received) |sink| result.extensions = sink.slice();

    // A required extension that never arrived fails the handshake, and the
    // caller learns which one.
    for (opts.required_extensions) |required| {
        if (!hasExtension(msg, required)) {
            if (opts.missing_out) |out| out.* = required;
            return error.MissingRequiredExtension;
        }
    }
    if (r.end != extensions_end) return error.InvalidExtensionLength;
    return result;
}

fn parseAlpn(ext: []const u8, offered: []const []const u8) ParseError![]const u8 {
    if (offered.len == 0) return error.UnsupportedExtension;
    if (ext.len < 3) return error.InvalidExtensionLength;
    var r: wire.Reader = .init(ext);
    const list_len = r.assumeRead(u16);
    if (list_len != ext.len - 2) return error.InvalidExtensionLength;
    const protocol_len = r.assumeRead(u8);
    if (protocol_len == 0) return error.EmptyAlpnProtocol;
    if (r.remaining().len < protocol_len) return error.InvalidExtensionLength;
    const protocol = r.assumeReadSlice(protocol_len);
    if (r.end != ext.len) return error.TooManyAlpnProtocols;
    // Return the caller's own offered entry rather than the message bytes:
    // the selection then borrows storage that outlives the record buffer, the
    // same way client_hello.selectAlpn returns the server's offered slice.
    for (offered) |candidate| {
        if (mem.eql(u8, candidate, protocol)) return candidate;
    }
    return error.UnofferedAlpnProtocol;
}

test "encode: empty EncryptedExtensions" {
    var out: [32]u8 = undefined;
    const msg = try encode(&out, null, false, null);
    try testing.expectEqualSlices(u8, &.{ 0x08, 0x00, 0x00, 0x02, 0x00, 0x00 }, msg);
    _ = try parse(msg, &.{}, .{});
}

test "encode: ALPN EncryptedExtensions" {
    var out: [32]u8 = undefined;
    const msg = try encode(&out, "h2", false, null);
    const result = try parse(msg, &.{ "h2", "http/1.1" }, .{});
    try testing.expectEqualStrings("h2", result.alpn_protocol.?);
}

// RFC 8446 §4.2.10 — server emits empty early_data extension in EE when
// accepting 0-RTT; the client reads early_data_accepted from the parsed EE.
test "encode: early_data accepted in EncryptedExtensions" {
    var out: [32]u8 = undefined;
    const msg = try encode(&out, null, true, null);
    // type(1) + length(3) + extensions_len(2) + early_data ext(4) = 10
    try testing.expectEqualSlices(u8, &.{
        0x08, 0x00, 0x00, 0x06, 0x00, 0x04, 0x00, 0x2a, 0x00, 0x00,
    }, msg);
    const result = try parse(msg, &.{}, .{ .offered_extensions = .initOne(.early_data) });
    try testing.expect(result.early_data_accepted);
}

// RFC 8446 §4.2.10 — early_data NOT included when the server declines 0-RTT.
test "encode: early_data omitted when not accepted" {
    var out: [32]u8 = undefined;
    const msg = try encode(&out, null, false, null);
    const result = try parse(msg, &.{}, .{ .offered_extensions = .initOne(.early_data) });
    try testing.expect(!result.early_data_accepted);
}

test "parse: valid EncryptedExtensions" {
    // type(1) + length(3) + extensions_len(2) + no extensions
    const msg = [_]u8{ 0x08, 0x00, 0x00, 0x02, 0x00, 0x00 };
    _ = try parse(&msg, &.{}, .{});
}

test "parse: ALPN selection" {
    const msg = [_]u8{
        0x08, 0x00, 0x00, 0x0b,
        0x00, 0x09, 0x00, 0x10,
        0x00, 0x05, 0x00, 0x03,
        0x02, 'h',  '2',
    };
    const result = try parse(&msg, &.{ "h2", "http/1.1" }, .{});
    try testing.expectEqualStrings("h2", result.alpn_protocol.?);
}

test "parse: rejects unsolicited ALPN" {
    const msg = [_]u8{
        0x08, 0x00, 0x00, 0x0b,
        0x00, 0x09, 0x00, 0x10,
        0x00, 0x05, 0x00, 0x03,
        0x02, 'h',  '2',
    };
    try testing.expectError(error.UnsupportedExtension, parse(&msg, &.{}, .{}));
}

test "parse: rejects unoffered ALPN" {
    const msg = [_]u8{
        0x08, 0x00, 0x00, 0x0b,
        0x00, 0x09, 0x00, 0x10,
        0x00, 0x05, 0x00, 0x03,
        0x02, 'h',  '2',
    };
    try testing.expectError(error.UnofferedAlpnProtocol, parse(&msg, &.{"http/1.1"}, .{}));
}

test "parse: rejects duplicate ALPN extension" {
    const msg = [_]u8{
        0x08, 0x00, 0x00, 0x14,
        0x00, 0x12, 0x00, 0x10,
        0x00, 0x05, 0x00, 0x03,
        0x02, 'h',  '2',  0x00,
        0x10, 0x00, 0x05, 0x00,
        0x03, 0x02, 'h',  '2',
    };
    try testing.expectError(error.DuplicateExtension, parse(&msg, &.{"h2"}, .{}));
}

test "parse: rejects multiple ALPN protocols" {
    const msg = [_]u8{
        0x08, 0x00, 0x00, 0x12,
        0x00, 0x10, 0x00, 0x10,
        0x00, 0x0c, 0x00, 0x0a,
        0x02, 'h',  '2',  0x06,
        's',  'p',  'd',  'y',
        '/',  '3',
    };
    try testing.expectError(error.TooManyAlpnProtocols, parse(&msg, &.{ "h2", "spdy/3" }, .{}));
}

// RFC 8446 §4.2 — extensions recognized for other handshake messages are
// forbidden in EncryptedExtensions.
test "parse: rejects forbidden supported_versions extension" {
    const msg = [_]u8{
        0x08, 0x00, 0x00, 0x08,
        0x00, 0x06, 0x00, 0x2b,
        0x00, 0x02, 0x03, 0x04,
    };
    try testing.expectError(error.UnexpectedExtension, parse(&msg, &.{}, .{}));
}

// RFC 8446 §4.2 — key_share belongs in ClientHello, ServerHello, and HRR, not
// EncryptedExtensions.
test "parse: rejects forbidden key_share extension" {
    const msg = [_]u8{
        0x08, 0x00, 0x00, 0x08,
        0x00, 0x06, 0x00, 0x33,
        0x00, 0x02, 0x00, 0x1d,
    };
    try testing.expectError(error.UnexpectedExtension, parse(&msg, &.{}, .{}));
}

// RFC 8446 §4.2 — recognized extensions in the wrong message are illegal.
test "parse: rejects forbidden heartbeat extension" {
    const msg = [_]u8{
        0x08, 0x00, 0x00, 0x06,
        0x00, 0x04, 0x00, 0x0f,
        0x00, 0x00,
    };
    try testing.expectError(error.UnexpectedExtension, parse(&msg, &.{}, .{}));
}

// RFC 8701 §3.1 — clients reject GREASE values negotiated by a server.
test "parse: rejects GREASE EncryptedExtensions extension" {
    const msg = [_]u8{
        0x08, 0x00, 0x00, 0x06,
        0x00, 0x04, 0x0a, 0x0a,
        0x00, 0x00,
    };
    try testing.expectError(error.UnexpectedExtension, parse(&msg, &.{}, .{}));
}

// RFC 8446 §4.2 — the server MUST NOT respond with an extension the client did
// not offer; an unknown extension type in EncryptedExtensions must be rejected.
test "parse: rejects unknown unsolicited extension" {
    // Extension type 0x5a5b is not a GREASE value and is not a recognized
    // EncryptedExtensions extension; it should be rejected with UnsupportedExtension.
    const msg = [_]u8{
        0x08, 0x00, 0x00, 0x08,
        0x00, 0x06, 0x5a, 0x5b,
        0x00, 0x02, 0x00, 0x00,
    };
    try testing.expectError(error.UnsupportedExtension, parse(&msg, &.{}, .{}));
}

// RFC 6066 §3 — server_name in EncryptedExtensions is a zero-length
// acknowledgment of the client's SNI offer; accepted only when offered.
test "parse: accepts server_name acknowledgment when SNI offered" {
    // server_name extension (type 0x0000) with empty extension_data (ext_len=0).
    const msg = [_]u8{
        0x08, 0x00, 0x00, 0x06,
        0x00, 0x04, 0x00, 0x00,
        0x00, 0x00,
    };
    _ = try parse(&msg, &.{}, .{ .offered_extensions = .initOne(.server_name) });
}

// RFC 6066 §3 / RFC 8446 §4.2 — server_name in EncryptedExtensions without a
// prior SNI offer is an unsolicited extension and must be rejected.
test "parse: rejects server_name when SNI not offered" {
    const msg = [_]u8{
        0x08, 0x00, 0x00, 0x06,
        0x00, 0x04, 0x00, 0x00,
        0x00, 0x00,
    };
    try testing.expectError(error.UnsupportedExtension, parse(&msg, &.{}, .{}));
}

// RFC 6066 §3 — the extension_data of an EE server_name acknowledgment MUST be
// empty; non-empty data is malformed.
test "parse: rejects server_name acknowledgment with non-empty extension_data" {
    // server_name (0x0000) with ext_len=2, which violates the "SHALL be empty" rule.
    const msg = [_]u8{
        0x08, 0x00, 0x00, 0x08,
        0x00, 0x06, 0x00, 0x00,
        0x00, 0x02, 0xde, 0xad,
    };
    try testing.expectError(
        error.InvalidExtensionLength,
        parse(&msg, &.{}, .{ .offered_extensions = .initOne(.server_name) }),
    );
}

// RFC 8449 §4 / RFC 8446 §4.2 — record_size_limit is defined for
// EncryptedExtensions; reject it unless the client offered it.
test "parse: rejects unoffered record_size_limit in EncryptedExtensions" {
    // record_size_limit (0x001c) with a 2-byte value (1024).
    const msg = [_]u8{
        0x08, 0x00, 0x00, 0x08,
        0x00, 0x06, 0x00, 0x1c,
        0x00, 0x02, 0x04, 0x00,
    };
    try testing.expectError(error.UnsupportedExtension, parse(&msg, &.{}, .{}));
}

// RFC 8449 §4 — record_size_limit in EncryptedExtensions acknowledges a
// ClientHello offer and carries a two-byte RecordSizeLimit value.
test "parse: accepts offered record_size_limit in EncryptedExtensions" {
    const msg = [_]u8{
        0x08, 0x00, 0x00, 0x08,
        0x00, 0x06, 0x00, 0x1c,
        0x00, 0x02, 0x04, 0x00,
    };
    const parsed = try parse(&msg, &.{}, .{
        .offered_extensions = .initOne(.record_size_limit),
    });
    try testing.expectEqual(@as(?u16, 1024), parsed.record_size_limit);
}

// RFC 8449 §4 — EncryptedExtensions encoding carries the server's exact limit
// and parse enforces the TLS 1.3 range at both boundaries.
test "record_size_limit: encode and TLS 1.3 value boundaries" {
    var out: [32]u8 = undefined;
    const msg = try encode(&out, null, false, 8165);
    try testing.expectEqualSlices(u8, &.{
        0x08, 0x00, 0x00, 0x08,
        0x00, 0x06, 0x00, 0x1c,
        0x00, 0x02, 0x1f, 0xe5,
    }, msg);
    const parsed = try parse(msg, &.{}, .{
        .offered_extensions = .initOne(.record_size_limit),
    });
    try testing.expectEqual(@as(?u16, 8165), parsed.record_size_limit);
    try testing.expectError(error.RecordSizeLimitTooSmall, encode(&out, null, false, 63));
    try testing.expectError(error.RecordSizeLimitTooLarge, encode(&out, null, false, 16386));

    for ([_]u16{ 0, 63 }) |limit| {
        const invalid = [_]u8{
            0x08, 0x00, 0x00,                  0x08,
            0x00, 0x06, 0x00,                  0x1c,
            0x00, 0x02, @truncate(limit >> 8), @truncate(limit),
        };
        try testing.expectError(error.RecordSizeLimitTooSmall, parse(&invalid, &.{}, .{
            .offered_extensions = .initOne(.record_size_limit),
        }));
    }
    const too_large = [_]u8{
        0x08, 0x00, 0x00, 0x08,
        0x00, 0x06, 0x00, 0x1c,
        0x00, 0x02, 0x40, 0x02,
    };
    try testing.expectError(error.RecordSizeLimitTooLarge, parse(&too_large, &.{}, .{
        .offered_extensions = .initOne(.record_size_limit),
    }));
}

// RFC 8449 §4 — record_size_limit extension_data is exactly two bytes.
test "parse: rejects malformed record_size_limit in EncryptedExtensions" {
    const msg = [_]u8{
        0x08, 0x00, 0x00, 0x07,
        0x00, 0x05, 0x00, 0x1c,
        0x00, 0x01, 0x40,
    };
    try testing.expectError(
        error.InvalidExtensionLength,
        parse(&msg, &.{}, .{ .offered_extensions = .initOne(.record_size_limit) }),
    );
}

// RFC 8446 §4.2.7 — supported_groups is allowed in EncryptedExtensions; the
// client must not act on it until handshake completion.
test "parse: ignores supported_groups extension" {
    const msg = [_]u8{
        0x08, 0x00, 0x00, 0x0a,
        0x00, 0x08, 0x00, 0x0a,
        0x00, 0x04, 0x00, 0x02,
        0x00, 0x1d,
    };
    _ = try parse(&msg, &.{}, .{});
}

test "parse: wrong handshake type" {
    const msg = [_]u8{ 0x01, 0x00, 0x00, 0x02, 0x00, 0x00 };
    try testing.expectError(error.InvalidHandshakeType, parse(&msg, &.{}, .{}));
}

test "parse: truncated" {
    const msg = [_]u8{ 0x08, 0x00, 0x00 };
    try testing.expectError(error.UnexpectedEof, parse(&msg, &.{}, .{}));
}

fn fuzzParse(_: void, input: []const u8) !void {
    const Offer = struct { alpn: []const []const u8, options: Options };
    const offers: [2]Offer = .{
        .{ .alpn = &.{}, .options = .{} },
        .{ .alpn = &.{ "h2", "http/1.1" }, .options = .{ .offered_extensions = .full } },
    };
    for (offers) |offer| {
        const parsed = parse(input, offer.alpn, offer.options) catch continue;
        if (parsed.alpn_protocol) |protocol| {
            try testing.expect(offer.alpn.len != 0);
            // The selection borrows the caller's offered entry, so it
            // outlives the EncryptedExtensions bytes it was parsed from.
            var matched = false;
            for (offer.alpn) |candidate| {
                if (protocol.ptr == candidate.ptr and protocol.len == candidate.len) matched = true;
            }
            try testing.expect(matched);
        }
    }
}

const fuzz_seeds: [2][]const u8 = .{
    "\x08\x00\x00\x02\x00\x00",
    "\x08\x00\x00\x19\x00\x17" ++
        "\x00\x00\x00\x00\x00\x1c\x00\x02\x04\x00" ++
        "\x00\x10\x00\x05\x00\x03\x02h2\x00\x2a\x00\x00",
};

// RFC 8446 §4.3.1 — arbitrary EncryptedExtensions preserve bounds and offered-only selection.
test "fuzz: EncryptedExtensions parser with empty and populated offers" {
    _ = try parse(fuzz_seeds[0], &.{}, .{});
    _ = try parse(fuzz_seeds[1], &.{"h2"}, .{ .offered_extensions = .full });
    try fuzz_compat.fuzzBytes(fuzzParse, {}, .{ .corpus = &fuzz_seeds });
}

// RFC 8446 §4.3.1 — every single-byte replacement preserves parser invariants.
test "EncryptedExtensions: bounded single-byte mutation sweep" {
    var input: [32]u8 = undefined;
    for (fuzz_seeds) |seed| {
        @memcpy(input[0..seed.len], seed);
        for (0..seed.len) |offset| {
            for (0..256) |byte| {
                input[offset] = @intCast(byte);
                try fuzzParse({}, input[0..seed.len]);
            }
            input[offset] = seed[offset];
        }
    }
}

/// True when the encoded EncryptedExtensions message carries `extension_type`.
fn hasExtension(msg: []const u8, wanted: u16) bool {
    if (msg.len < 6) return false;
    var r: wire.Reader = .init(msg);
    r.assumeSkip(4);
    const extensions_len = r.assumeRead(u16);
    const end = r.end + extensions_len;
    if (end > msg.len) return false;
    while (r.end + 4 <= end) {
        const current = r.assumeRead(u16);
        const ext_len = r.assumeRead(u16);
        if (r.end + ext_len > end) return false;
        if (current == wanted) return true;
        r.assumeSkip(ext_len);
    }
    return false;
}

// RFC 8446 §4.3.1 — a caller-supplied extension round-trips verbatim, and a
// required one that is absent fails with its type named.
test "extras: round-trip through encode and parse" {
    var buf: [128]u8 = undefined;
    const extras = [_]extension_type.ExtraExtension{
        .{ .extension_type = 0x0039, .data = &.{ 0x01, 0x02, 0x03 } },
    };
    const msg = try encodeWithExtensions(&buf, "h2", false, null, extras[0..]);

    var slots: [4]extension_type.ExtraExtension = undefined;
    var sink: ExtensionSink = .init(&slots);
    var missing: u16 = 0;
    const parsed = try parse(msg, &.{"h2"}, .{
        .allowed_extensions = extras[0..],
        .received = &sink,
        .required_extensions = &.{0x0039},
        .missing_out = &missing,
    });
    try testing.expectEqualStrings("h2", parsed.alpn_protocol.?);
    try testing.expectEqual(@as(usize, 1), parsed.extensions.len);
    try testing.expectEqual(@as(u16, 0x0039), parsed.extensions[0].extension_type);
    try testing.expectEqualSlices(u8, extras[0].data, parsed.extensions[0].data);
}

test "extras: a required extension that is absent names itself" {
    var buf: [64]u8 = undefined;
    const msg = try encode(&buf, null, false, null);
    var missing: u16 = 0;
    try testing.expectError(error.MissingRequiredExtension, parse(msg, &.{}, .{
        .required_extensions = &.{0x0039},
        .missing_out = &missing,
    }));
    try testing.expectEqual(@as(u16, 0x0039), missing);
}

test "extras: an unlisted unknown type is still unsupported" {
    var buf: [64]u8 = undefined;
    const extras = [_]extension_type.ExtraExtension{
        .{ .extension_type = 0x1234, .data = &.{} },
    };
    const msg = try encodeWithExtensions(&buf, null, false, null, extras[0..]);
    try testing.expectError(error.UnsupportedExtension, parse(msg, &.{}, .{}));
}

test "extras: the encoder refuses a type it writes itself" {
    var buf: [64]u8 = undefined;
    const reserved = [_]u16{
        @backingInt(ExtensionType.alpn),
        @backingInt(ExtensionType.record_size_limit),
    };
    for (reserved) |extension| {
        const extras = [_]extension_type.ExtraExtension{
            .{ .extension_type = extension, .data = &.{} },
        };
        try testing.expectError(
            error.ReservedExtension,
            encodeWithExtensions(&buf, null, false, null, extras[0..]),
        );
    }
}
