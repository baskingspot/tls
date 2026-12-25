//! Shared TLS 1.3 engine helpers.
//!
//! Handshake wire helpers plus the connected record-path core shared by the
//! handshake engines and the compact `EstablishedSession` extracted at
//! handshake completion: record classification, KeyUpdate reassembly and
//! ratchet discipline, the encrypted alert path, and the connected event
//! shapes. RFC 8446 §4, §4.6.3, §5.1, §6.

const std = @import("std");
const crypto = std.crypto;
const assert = std.debug.assert;
const mem = std.mem;
const testing = std.testing;

const buffer = @import("stdx").buffer;

const alert = @import("alert.zig");
const frame = @import("frame.zig");
const fuzz_compat = @import("fuzz_compat.zig");
const levels = @import("level.zig");
const RecordLayer = @import("RecordLayer.zig");
const wire = @import("wire.zig");

/// One parsed NewSessionTicket post-handshake message. RFC 8446 §4.6.1. Named
/// here because `Event.new_session_ticket` and `ReceiveEvent.new_session_ticket`
/// carry it, and both shapes are defined here.
pub const NewSessionTicket = @import("NewSessionTicket.zig");

pub const max_post_handshake_key_updates = 16;
pub const max_post_handshake_new_session_tickets = 32;
// Retained for the server-side KeyUpdate counter.
pub const max_post_handshake_messages = max_post_handshake_key_updates;
pub const SendError = RecordLayer.EncryptError || error{
    PendingWrite,
    PendingKeyUpdateResponse,
};
pub const KeyUpdateSender = enum { client, server };

/// RFC 8446 §4 — handshake messages use a 1-byte type and 24-bit length.
const handshake_header_len = 4;
/// RFC 8446 §4.6.3 — KeyUpdate is a 4-byte handshake header plus a 1-byte
/// request body, so a fixed 5-byte buffer reassembles one fragmented across
/// records (§5.1).
pub const key_update_body_len = 1;
pub const key_update_total_len = handshake_header_len + key_update_body_len;

/// What a handled inbound record yielded. One shape covers both the handshake
/// and connected phases, for both roles. `new_session_ticket` is client-role
/// only, because tickets are server-issued; a connected client engine returns
/// it for post-handshake tickets. Connected engines never return `write`: a
/// KeyUpdate response is carried in `KeyUpdateEvent.response`.
pub const Event = union(enum) {
    /// Decrypted application data (a slice into the caller's record buffer).
    application_data: []const u8,
    /// A record that MUST be written to the transport before the engine may be
    /// called again — the server's ServerHello, the client's Finished, or a
    /// KeyUpdate response from either role. Written into `out`.
    write: []const u8,
    /// The peer's KeyUpdate ratcheted one or both traffic keys. See
    /// `KeyUpdateEvent` for details. RFC 8446 §4.6.3, §7.2.
    key_update: KeyUpdateEvent,
    /// Client role only: the server sent a NewSessionTicket post-handshake.
    /// The caller may call `deriveSessionTicket` to obtain a storable
    /// `SessionTicket` (identity + PSK + age/lifetime). The parsed fields
    /// borrow the caller's record buffer or the bound reassembly buffer; copy
    /// what you need before the next `handleRecord` / `receive`. RFC 8446 §4.6.1.
    new_session_ticket: NewSessionTicket,
    /// Handled internally; nothing for the caller to do.
    none,
    /// The peer sent close_notify.
    closed,
};

/// Connected-state receive result. This path owns only RX state, so callers can
/// process inbound records while an unrelated TX record remains in flight.
pub const ReceiveEvent = union(enum) {
    application_data: []const u8,
    /// The RX key is already ratcheted. For `update_requested`, the caller MUST
    /// send `update_not_requested` before its next application-data record.
    /// RFC 8446 §4.6.3, §7.2.
    key_update: KeyUpdateRequest,
    /// Client role only: see `Event.new_session_ticket`. A server never
    /// receives one, because tickets are issued by the server.
    new_session_ticket: NewSessionTicket,
    none,
    closed,
};

/// Surfaced when a peer KeyUpdate changes one or both traffic-key epochs.
/// RFC 8446 §4.6.3. For kTLS callers: `rx` means the kernel RX path is paused
/// (EKEYEXPIRED) until the new key is installed via `setsockopt(TLS_RX)`;
/// `tx` means the caller must reinstall `TLS_TX` after writing `response` and
/// calling `completeWrite()`.
pub const KeyUpdateEvent = struct {
    /// Record to send first (the KeyUpdate response), or null if the peer sent
    /// `update_not_requested` and no response is needed. The caller MUST write
    /// this to the transport and call `completeWrite()` before reinstalling
    /// `TLS_TX`. The response is encrypted under the OLD TX key — the engine
    /// ratchets TX inside `sendKeyUpdate` after encryption.
    response: ?[]const u8,
    /// RX traffic key was ratcheted — caller must reinstall `TLS_RX`.
    rx: bool,
    /// TX traffic key was ratcheted (we are sending a KeyUpdate response) —
    /// caller must reinstall `TLS_TX` after writing `response` and calling
    /// `completeWrite()`.
    tx: bool,
};

pub const ReceiveError =
    RecordLayer.DecryptError || alert.ParseError ||
    error{ UnexpectedEof, UnexpectedRecord, UnexpectedMessage, IllegalParameter } ||
    error{ TooManyKeyUpdates, PeerAlert };
/// Client-role connected receive errors: the shared receive set plus the two
/// post-handshake outcomes only a client sees — a NewSessionTicket flood
/// (RFC 8446 §4.6.1) and a known handshake message delivered at the wrong
/// encryption level (RFC 9001 §4.1.3).
pub const ClientReceiveError = ReceiveError || NewSessionTicket.ParseError ||
    error{ TooManyNewSessionTickets, WrongLevel };
pub const AlertError = RecordLayer.EncryptError || error{ BufferTooShort, PendingWrite };

/// True when the engine type has `field`. Asserts the helper was called on a
/// mutable engine pointer.
fn requireEngineField(comptime T: type, comptime field: []const u8) bool {
    const Ptr = switch (@typeInfo(T)) {
        .pointer => |ptr| blk: {
            if (ptr.size != .one or ptr.attrs.@"const")
                @compileError("engine helpers expect a mutable engine pointer");
            break :blk ptr;
        },
        else => @compileError("engine helpers expect a mutable engine pointer"),
    };
    return @hasField(Ptr.child, field);
}

fn requireHandshakeShape(comptime T: type) void {
    // `state` is deliberately not required: EstablishedSession has no state
    // field because it is connected by construction. Handshake adapters assert
    // their public connected precondition before entering these helpers.
    inline for (&.{ "pending_write", "key_update_obligation", "tx" }) |field| {
        if (!requireEngineField(T, field))
            @compileError("engine helpers expect a " ++ field ++ " field");
    }
}

/// Assert the connected precondition on engines that carry a `state` field.
/// EstablishedSession is connected by construction and carries none.
inline fn assertConnected(self: anytype) void {
    if (@hasField(@TypeOf(self.*), "state")) assert(self.state == .connected);
}

/// The field set every connected record path touches: traffic record layers,
/// KeyUpdate reassembly, the post-handshake flood counter, the latest peer
/// alert, the owed KeyUpdate response, and the TX latch. Handshake adapters
/// keep suite state in `core.suite`; EstablishedSession keeps it in `suite`.
fn requireEstablishedShape(comptime T: type) void {
    inline for (&.{
        "rx",                   "tx",              "ku_frag",
        "post_handshake_count", "last_peer_alert", "key_update_obligation",
        "pending_write",
    }) |field| {
        if (!requireEngineField(T, field))
            @compileError("established helpers expect a " ++ field ++ " field");
    }
    if (!requireEngineField(T, "core") and !requireEngineField(T, "suite_state") and
        !requireEngineField(T, "suite"))
        @compileError("established helpers expect core.suite or a suite field");
}

pub fn validateChangeCipherSpec(fragment: []const u8) error{UnexpectedRecord}!void {
    if (fragment.len != 1 or fragment[0] != 0x01) return error.UnexpectedRecord;
}

pub fn decryptProtected(
    rx: *RecordLayer.Rx,
    record: []u8,
) (RecordLayer.DecryptError || error{UnexpectedMessage})!RecordLayer.DecryptedRecord {
    return rx.decrypt(record) catch |err| switch (err) {
        error.InvalidInnerPlaintext => error.UnexpectedMessage,
        else => err,
    };
}

pub fn sendApplicationData(self: anytype, plaintext: []const u8, out: []u8) SendError![]u8 {
    comptime requireHandshakeShape(@TypeOf(self));
    assertConnected(self);
    if (self.pending_write.isPending()) return error.PendingWrite;
    if (self.key_update_obligation == .response_owed) {
        return error.PendingKeyUpdateResponse;
    }
    const record = try self.tx.encrypt(.application_data, plaintext, out);
    self.pending_write.mark();
    return record;
}

pub fn sendPreparedApplicationData(
    self: anytype,
    plaintext_len: usize,
    out: []u8,
) SendError![]u8 {
    comptime requireHandshakeShape(@TypeOf(self));
    assertConnected(self);
    if (self.pending_write.isPending()) return error.PendingWrite;
    if (self.key_update_obligation == .response_owed) {
        return error.PendingKeyUpdateResponse;
    }
    const record = try self.tx.encryptPrepared(.application_data, plaintext_len, out);
    self.pending_write.mark();
    return record;
}

pub fn sendKeyUpdate(
    comptime sender: KeyUpdateSender,
    self: anytype,
    out: []u8,
    request: KeyUpdateRequest,
) SendError![]u8 {
    comptime requireHandshakeShape(@TypeOf(self));
    assertConnected(self);
    if (self.pending_write.isPending()) return error.PendingWrite;
    var msg: [5]u8 = undefined;
    var writer: wire.Writer = .init(&msg);
    writer.appendAssumeCapacity(Type, .key_update);
    writer.appendAssumeCapacity(u24, 1);
    writer.appendAssumeCapacity(KeyUpdateRequest, request);
    const record = try self.tx.encrypt(.handshake, &msg, out);
    try ratchetKtlsTx(sender, self, request);
    self.pending_write.mark();
    return record;
}

/// Advance the send traffic secret after an external TLS record layer has sent
/// a KeyUpdate under the old key. `request` describes the record already sent.
/// The caller must serialize the send and subsequent key installation around
/// this call. RFC 8446 §4.6.3.
pub fn ratchetKtlsTx(
    comptime sender: KeyUpdateSender,
    self: anytype,
    request: KeyUpdateRequest,
) SendError!void {
    comptime requireHandshakeShape(@TypeOf(self));
    assertConnected(self);
    if (self.pending_write.isPending()) return error.PendingWrite;
    const suite = if (@hasField(@TypeOf(self.*), "core"))
        &self.core.suite
    else if (@hasField(@TypeOf(self.*), "suite_state"))
        &self.suite_state
    else
        &self.suite;
    var next_tx = switch (sender) {
        .client => try suite.ratchetClientTx(),
        .server => try suite.ratchetServerTx(),
    };
    // RFC 8449 §4 fixes the negotiated limit for every later traffic epoch.
    next_tx.inner_limit = self.tx.inner_limit;
    self.tx.deinit();
    self.tx = next_tx;
    if (request == .update_not_requested) self.key_update_obligation = .none;
}

/// Reassemble one post-handshake KeyUpdate from `content`, which may be a
/// fragment continuing `ku_frag` (RFC 8446 §5.1). Returns null while the
/// message is still incomplete. On completion: enforces the
/// consecutive-KeyUpdate flood cap, ratchets RX, and records an owed response
/// for update_requested (§4.6.3). Server role — an inbound KeyUpdate ratchets
/// the client (peer) application traffic secret.
fn reassembleServerKeyUpdate(self: anytype, content: []u8) ReceiveError!?KeyUpdateRequest {
    comptime requireEstablishedShape(@TypeOf(self));
    for (content, 0..) |byte, i| {
        if (self.ku_frag.len == 0 and byte != @backingInt(Type.key_update)) {
            self.ku_frag.clear();
            return error.UnexpectedMessage;
        }
        if (self.ku_frag.remainingCapacity() == 0) {
            self.ku_frag.clear();
            return error.UnexpectedMessage;
        }
        self.ku_frag.appendAssumeCapacity(byte);

        if (self.ku_frag.len < handshake_header_len) continue;

        const frag = self.ku_frag.constSlice();
        const body_len = (@as(usize, frag[1]) << 16) |
            (@as(usize, frag[2]) << 8) |
            (@as(usize, frag[3]));
        if (body_len != key_update_body_len) {
            self.ku_frag.clear();
            return error.UnexpectedEof;
        }
        if (self.ku_frag.len < key_update_total_len) continue;

        // RFC 8446 §5.1: a message immediately preceding a key change must
        // align with a record boundary. Reject before ratcheting if this
        // record contains anything after the KeyUpdate.
        if (self.ku_frag.len != key_update_total_len) unreachable;
        if (i + 1 != content.len) {
            self.ku_frag.clear();
            return error.UnexpectedMessage;
        }

        const request = parseKeyUpdate(frag) catch |err| {
            self.ku_frag.clear();
            return err;
        };
        self.post_handshake_count +|= 1;
        if (self.post_handshake_count > max_post_handshake_messages) {
            self.ku_frag.clear();
            return error.TooManyKeyUpdates;
        }
        const suite = if (@hasField(@TypeOf(self.*), "core"))
            &self.core.suite
        else if (@hasField(@TypeOf(self.*), "suite_state"))
            &self.suite_state
        else
            &self.suite;
        var next_rx = suite.ratchetClientRx() catch |err| {
            self.ku_frag.clear();
            return err;
        };
        // RFC 8449 §4 fixes the negotiated limit for every later traffic epoch.
        next_rx.inner_limit = self.rx.inner_limit;
        self.rx.deinit();
        self.rx = next_rx;
        self.ku_frag.clear();
        if (request == .update_requested) {
            self.key_update_obligation = .response_owed;
        }

        return request;
    }
    return null;
}

/// Classify one decrypted connected-state record payload. Server role: the
/// connected receive path shared by ServerHandshake and the extracted
/// EstablishedSession. Application data resets the consecutive-KeyUpdate
/// counter (the flood cap); handshake content must be exactly one KeyUpdate
/// aligned to the record boundary (§5.1); alerts either close (close_notify,
/// §6.1) or surface as PeerAlert (§6.2).
pub fn serverReceivePlaintext(
    self: anytype,
    content_type: frame.ContentType,
    content: []u8,
) ReceiveError!ReceiveEvent {
    comptime requireEstablishedShape(@TypeOf(self));
    switch (content_type) {
        .application_data => {
            if (self.ku_frag.len != 0) {
                self.ku_frag.clear();
                return error.UnexpectedMessage;
            }
            if (content.len > 0) self.post_handshake_count = 0;
            return .{ .application_data = content };
        },
        .handshake => {
            if (content.len == 0) {
                self.ku_frag.clear();
                return error.UnexpectedMessage;
            }
            const request = (try reassembleServerKeyUpdate(self, content)) orelse return .none;
            return .{ .key_update = request };
        },
        .alert => {
            if (self.ku_frag.len != 0) {
                self.ku_frag.clear();
                return error.UnexpectedMessage;
            }
            const a = try alert.parse(content);
            if (a.isCloseNotify()) return .closed;
            self.last_peer_alert = a;
            return error.PeerAlert;
        },
        else => return error.UnexpectedRecord,
    }
}

/// Decrypt and classify one complete connected-state record. Server role;
/// mutates RX only, so an unrelated TX record may still be in flight.
pub fn serverReceiveRecord(self: anytype, record: []u8) ReceiveError!ReceiveEvent {
    comptime requireEstablishedShape(@TypeOf(self));
    const dec = try decryptProtected(&self.rx, record);
    return serverReceivePlaintext(self, dec.content_type, dec.content);
}

/// The server's connected handleRecord path: receive one record and, for an
/// inbound update_requested KeyUpdate, produce the response record in `out`
/// (RFC 8446 §4.6.3), encrypted under the old TX key.
pub fn serverHandleConnected(
    self: anytype,
    record: []u8,
    out: []u8,
) (ReceiveError || SendError)!Event {
    comptime requireEstablishedShape(@TypeOf(self));
    return switch (try serverReceiveRecord(self, record)) {
        .application_data => |data| .{ .application_data = data },
        .key_update => |request| if (request == .update_requested) blk: {
            const response = try sendKeyUpdate(.server, self, out, .update_not_requested);
            break :blk .{ .key_update = .{ .response = response, .rx = true, .tx = true } };
        } else .{ .key_update = .{ .response = null, .rx = true, .tx = false } },
        .none => .none,
        .closed => .closed,
        // Tickets are server-issued (RFC 8446 §4.6.1), so the server receive
        // path below never produces this arm.
        .new_session_ticket => unreachable,
    };
}

/// The field set every connected client record path touches: traffic record
/// layers, the TX latch, and the owed KeyUpdate response, plus either the
/// handshake core (which owns the flood counters and peer alert) or the
/// extracted client session's fields.
fn requireClientShape(comptime T: type) void {
    inline for (&.{ "rx", "tx", "pending_write", "key_update_obligation" }) |field| {
        if (!requireEngineField(T, field))
            @compileError("client connected helpers expect a " ++ field ++ " field");
    }
    if (!requireEngineField(T, "core") and !requireEngineField(T, "suite"))
        @compileError("client connected helpers expect core or a suite field");
}

/// Post-handshake handshake-message reassembly buffer. The handshake engine
/// borrows its existing flight buffer; the extracted compact session carries a
/// caller-bound slice so no allocation is needed after extraction.
inline fn clientReassemblyBuffer(self: anytype) *buffer.Slice(u8) {
    if (@hasField(@TypeOf(self.*), "core")) return &self.handshake_buf;
    return &self.post_handshake_buf;
}

inline fn clientHasReassemblyFragment(self: anytype) bool {
    return clientReassemblyBuffer(self).len != 0;
}

inline fn clientReassemblySkip(self: anytype) *usize {
    if (@hasField(@TypeOf(self.*), "core")) return &self.handshake_skip;
    return &self.post_handshake_skip;
}

inline fn clientCopyReassemblyBuffer(dst: anytype, src: anytype) void {
    if (@hasField(@TypeOf(dst.*), "core")) {
        dst.handshake_buf = src.handshake_buf;
        dst.handshake_skip = src.handshake_skip;
    } else {
        dst.post_handshake_buf = src.post_handshake_buf;
        dst.post_handshake_skip = src.post_handshake_skip;
    }
}

fn clientIsReassemblable(byte: u8) bool {
    return byte == @backingInt(Type.key_update) or
        byte == @backingInt(Type.new_session_ticket);
}

inline fn clientKeyUpdateCount(self: anytype) *u8 {
    if (@hasField(@TypeOf(self.*), "core"))
        return &self.core.phase.connected.key_update_count;
    return &self.key_update_count;
}

inline fn clientNewSessionTicketCount(self: anytype) *u8 {
    if (@hasField(@TypeOf(self.*), "core"))
        return &self.core.phase.connected.new_session_ticket_count;
    return &self.new_session_ticket_count;
}

inline fn clientLastAlertPtr(self: anytype) *?alert.Alert {
    if (@hasField(@TypeOf(self.*), "core")) return &self.core.last_alert;
    return &self.last_peer_alert;
}

inline fn clientRatchetServerRx(self: anytype) !RecordLayer.Rx {
    if (@hasField(@TypeOf(self.*), "core")) return self.core.suite.ratchetServerRx();
    return self.suite.ratchetServerRx();
}

inline fn clientRatchetClientTx(self: anytype) !RecordLayer.Tx {
    if (@hasField(@TypeOf(self.*), "core")) return self.core.suite.ratchetClientTx();
    return self.suite.ratchetClientTx();
}

/// Copy only the peer-server application traffic secret from a staged RX
/// commit. Never touches the client TX secret or any transcript material.
inline fn clientCopyServerSecret(dst: anytype, src: anytype) void {
    if (@hasField(@TypeOf(dst.*), "core")) {
        dst.core.suite.copyServerAppSecretFrom(&src.core.suite);
    } else {
        dst.suite.copyServerSecretFrom(&src.suite);
    }
}

/// Copy only this client's own application traffic secret from a staged TX
/// commit.
inline fn clientCopyClientSecret(dst: anytype, src: anytype) void {
    if (@hasField(@TypeOf(dst.*), "core")) {
        dst.core.suite.copyClientAppSecretFrom(&src.core.suite);
    } else {
        dst.suite.copyClientSecretFrom(&src.suite);
    }
}

inline fn clientCommitRxCounters(dst: anytype, src: anytype) void {
    clientKeyUpdateCount(dst).* = clientKeyUpdateCount(src).*;
    clientNewSessionTicketCount(dst).* = clientNewSessionTicketCount(src).*;
}

/// RFC 8446 §4.6.1, §4.6.3 — non-empty application data resets both
/// post-handshake burst budgets; empty records carry no data and do not.
inline fn clientProvideApplicationData(self: anytype, plaintext: []const u8) void {
    if (plaintext.len == 0) return;
    clientKeyUpdateCount(self).* = 0;
    clientNewSessionTicketCount(self).* = 0;
}

/// Traffic layers retired by one connected client control operation: the
/// moved-from copies are wiped on rollback (the handshake or session still
/// owns its originals) and freed after the staged state commits.
const ClientConnectedRetired = struct {
    rx: ?RecordLayer.Rx = null,
    tx: ?RecordLayer.Tx = null,

    fn deinit(self: *ClientConnectedRetired) void {
        if (self.rx) |*layer| layer.deinit();
        if (self.tx) |*layer| layer.deinit();
        self.* = undefined;
    }

    fn secureZeroMovedFrom(self: *ClientConnectedRetired) void {
        if (self.rx) |*layer| layer.secureZeroMovedFrom();
        if (self.tx) |*layer| layer.secureZeroMovedFrom();
    }
};

fn clientSendKeyUpdateInPlace(
    self: anytype,
    out: []u8,
    request: KeyUpdateRequest,
    retired_tx: *?RecordLayer.Tx,
) SendError![]u8 {
    comptime requireClientShape(@TypeOf(self));
    var msg: [5]u8 = undefined;
    var writer: wire.Writer = .init(&msg);
    writer.appendAssumeCapacity(Type, .key_update);
    writer.appendAssumeCapacity(u24, 1);
    writer.appendAssumeCapacity(KeyUpdateRequest, request);
    const record = try self.tx.encrypt(.handshake, &msg, out);
    var next_tx = try clientRatchetClientTx(self);
    // RFC 8449 §4 fixes the negotiated limit for every later traffic epoch.
    next_tx.inner_limit = self.tx.inner_limit;
    retired_tx.* = self.tx;
    self.tx = next_tx;
    if (request == .update_not_requested) self.key_update_obligation = .none;
    self.pending_write.mark();
    return record;
}

/// Serialize and encrypt a KeyUpdate under the current TX key, then ratchet
/// the TX secret (RFC 8446 §4.6.3). Transactional: a failure leaves the TX
/// layer, sequence number, and obligation unchanged.
pub fn clientSendKeyUpdate(
    self: anytype,
    out: []u8,
    request: KeyUpdateRequest,
) SendError![]u8 {
    comptime requireClientShape(@TypeOf(self));
    assertConnected(self);
    if (self.pending_write.isPending()) return error.PendingWrite;
    var staged = self.*;
    defer crypto.secureZero(u8, mem.asBytes(&staged));
    var retired_tx: ?RecordLayer.Tx = null;
    errdefer if (retired_tx != null) staged.tx.deinit();
    const record = try clientSendKeyUpdateInPlace(&staged, out, request, &retired_tx);
    if (retired_tx) |*old| old.deinit();
    // TX owns only the send layer, its traffic secret, the write latch, and
    // clearing an answered KeyUpdate obligation. RX state is left untouched
    // so a concurrent reader cannot lose an RX ratchet or counter update.
    self.tx = staged.tx;
    clientCopyClientSecret(self, &staged);
    self.pending_write = staged.pending_write;
    if (request == .update_not_requested) self.key_update_obligation = .none;
    return record;
}

/// Client-role post-handshake record payload: classify decrypted bytes into
/// application data, a KeyUpdate, a NewSessionTicket, or an alert. The
/// caller stages when a rollback is required.
fn clientReceiveControlInPlace(
    self: anytype,
    content_type: frame.ContentType,
    content: []u8,
    retired_rx: *?RecordLayer.Rx,
) ClientReceiveError!ReceiveEvent {
    comptime requireClientShape(@TypeOf(self));
    return switch (content_type) {
        .application_data => blk: {
            if (clientHasReassemblyFragment(self)) return error.UnexpectedMessage;
            clientProvideApplicationData(self, content);
            break :blk .{ .application_data = content };
        },
        .handshake => clientReceiveHandshake(self, content, retired_rx),
        .alert => {
            if (clientHasReassemblyFragment(self)) return error.UnexpectedMessage;
            const parsed = try alert.parse(content);
            // RFC 8446 §6.1 — close_notify is a clean close, not an error and
            // never replaces the recorded peer alert.
            if (parsed.isCloseNotify()) return .closed;
            clientLastAlertPtr(self).* = parsed;
            return error.PeerAlert;
        },
        else => error.UnexpectedRecord,
    };
}

const ClientHandshakePayload = struct {
    event: ReceiveEvent = .none,
    consumed: usize = 0,
    incomplete: bool = false,
};

/// Parse every complete handshake message in `content`, applying their
/// post-handshake effects. A trailing partial message is reported by
/// `incomplete` with `consumed` before it; the caller retains that suffix in
/// the reassembly buffer for the next record (RFC 8446 §5.1).
fn clientProcessHandshakePayload(
    self: anytype,
    content: []const u8,
    retired_rx: *?RecordLayer.Rx,
) ClientReceiveError!ClientHandshakePayload {
    comptime requireClientShape(@TypeOf(self));
    var outcome: ClientHandshakePayload = .{};
    var response = false;
    var saw_key_update = false;
    var ticket: ?NewSessionTicket = null;
    var reader: Reader = .init(content);
    while (true) {
        const maybe_msg = reader.next() catch |err| switch (err) {
            error.UnexpectedEof => {
                outcome.consumed = reader.r.end;
                outcome.incomplete = true;
                break;
            },
        };
        const msg = maybe_msg orelse {
            outcome.consumed = reader.r.end;
            break;
        };
        // RFC 8446 §5.1 — a KeyUpdate must be the last message in its record.
        if (msg.type == .key_update and reader.r.remaining().len != 0)
            return error.UnexpectedMessage;
        try levels.check(msg.type, .application);
        switch (msg.type) {
            .key_update => {
                const request = try parseKeyUpdate(msg.raw);
                const count = clientKeyUpdateCount(self);
                count.* +|= 1;
                if (count.* > max_post_handshake_key_updates)
                    return error.TooManyKeyUpdates;
                var next_rx = try clientRatchetServerRx(self);
                // RFC 8449 §4 fixes the negotiated limit for every later
                // traffic epoch.
                next_rx.inner_limit = self.rx.inner_limit;
                retired_rx.* = self.rx;
                self.rx = next_rx;
                response = request == .update_requested;
                saw_key_update = true;
            },
            .new_session_ticket => {
                const count = clientNewSessionTicketCount(self);
                count.* +|= 1;
                if (count.* > max_post_handshake_new_session_tickets)
                    return error.TooManyNewSessionTickets;
                ticket = try .parse(msg.raw);
            },
            else => return error.UnexpectedMessage,
        }
    }
    if (response) self.key_update_obligation = .response_owed;
    if (saw_key_update) {
        outcome.event = .{ .key_update = if (response)
            .update_requested
        else
            .update_not_requested };
    } else if (ticket) |parsed| {
        outcome.event = .{ .new_session_ticket = parsed };
    }
    return outcome;
}

fn clientReceiveHandshake(
    self: anytype,
    content: []const u8,
    retired_rx: *?RecordLayer.Rx,
) ClientReceiveError!ReceiveEvent {
    comptime requireClientShape(@TypeOf(self));
    if (content.len == 0) return error.UnexpectedMessage;
    const buf = clientReassemblyBuffer(self);
    const skip = clientReassemblySkip(self);
    if (skip.* != 0) {
        const pending = buf.constSlice();
        assert(skip.* < pending.len);
        buf.retainFromAssumeCapacity(pending[skip.*..]);
        skip.* = 0;
    }
    if (buf.len != 0) {
        buf.appendSlice(content) catch return error.UnexpectedEof;
        const pending = buf.constSlice();
        const outcome = try clientProcessHandshakePayload(self, pending, retired_rx);
        if (outcome.incomplete) {
            const fragment = pending[outcome.consumed..];
            if (fragment.len == 0 or !clientIsReassemblable(fragment[0])) {
                buf.clear();
                skip.* = 0;
                return error.UnexpectedEof;
            }
            // A complete ticket in `outcome.event` borrows `buf`; keep the
            // consumed prefix intact until the next receive compacts it.
            skip.* = outcome.consumed;
        } else {
            buf.clear();
            skip.* = 0;
        }
        return outcome.event;
    }
    const outcome = try clientProcessHandshakePayload(self, content, retired_rx);
    if (outcome.incomplete) {
        const fragment = content[outcome.consumed..];
        if (fragment.len == 0 or !clientIsReassemblable(fragment[0]))
            return error.UnexpectedEof;
        if (buf.remainingCapacity() < fragment.len) return error.UnexpectedEof;
        buf.appendSliceAssumeCapacity(fragment);
    }
    return outcome.event;
}

/// Transactionally classify one already-decrypted post-handshake control
/// payload (handshake, alert, or application data on the kTLS path).
noinline fn clientReceiveControl(
    self: anytype,
    content_type: frame.ContentType,
    content: []u8,
) ClientReceiveError!ReceiveEvent {
    @branchHint(.cold);
    comptime requireClientShape(@TypeOf(self));
    var staged = self.*;
    defer crypto.secureZero(u8, mem.asBytes(&staged));
    // Capture only a newly owed response from this control operation, never
    // a stale snapshot that could resurrect an obligation TX already cleared.
    staged.key_update_obligation = .none;
    var retired_rx: ?RecordLayer.Rx = null;
    errdefer if (retired_rx != null) staged.rx.deinit();
    const event = clientReceiveControlInPlace(
        &staged,
        content_type,
        content,
        &retired_rx,
    ) catch |err| {
        if (err == error.PeerAlert)
            clientLastAlertPtr(self).* = clientLastAlertPtr(&staged).*;
        return err;
    };
    // RX owns only the receive layer, the peer-server traffic secret, the
    // flood counters, the peer alert, and the KeyUpdate obligation. TX state
    // (tx, tx.seq, pending_write, client traffic secret) is never written
    // back, so an unrelated writer cannot have its nonce sequence rewound.
    if (retired_rx) |*old| {
        old.deinit();
        self.rx = staged.rx;
    }
    clientCopyServerSecret(self, &staged);
    clientCopyReassemblyBuffer(self, &staged);
    clientCommitRxCounters(self, &staged);
    if (staged.key_update_obligation == .response_owed)
        self.key_update_obligation = .response_owed;
    return event;
}

/// Client-role kTLS receive path: a payload already decrypted by the kernel.
/// RX-only: safe while an unrelated TX record is in flight.
pub fn clientReceivePlaintext(
    self: anytype,
    content_type: frame.ContentType,
    content: []u8,
) ClientReceiveError!ReceiveEvent {
    comptime requireClientShape(@TypeOf(self));
    assertConnected(self);
    if (content_type == .application_data) {
        if (clientHasReassemblyFragment(self)) return error.UnexpectedMessage;
        clientProvideApplicationData(self, content);
        return .{ .application_data = content };
    }
    return clientReceiveControl(self, content_type, content);
}

/// Client-role connected receive: decrypt and classify one complete record.
/// RX-only: safe while an unrelated TX record is in flight. A received
/// update_requested KeyUpdate sets the response obligation without producing
/// the response — the caller serializes it against its own TX.
pub fn clientReceiveRecord(
    self: anytype,
    record: []u8,
) ClientReceiveError!ReceiveEvent {
    comptime requireClientShape(@TypeOf(self));
    assertConnected(self);
    const saved_seq = self.rx.seq;
    errdefer self.rx.seq = saved_seq;
    const dec = try decryptProtected(&self.rx, record);
    if (dec.content_type == .application_data) {
        if (clientHasReassemblyFragment(self)) return error.UnexpectedMessage;
        clientProvideApplicationData(self, dec.content);
        return .{ .application_data = dec.content };
    }
    return clientReceiveControl(self, dec.content_type, dec.content);
}

noinline fn clientHandleConnectedPlaintext(
    self: anytype,
    content_type: frame.ContentType,
    content: []u8,
    out: []u8,
    retired: *ClientConnectedRetired,
) (ClientReceiveError || SendError)!Event {
    @branchHint(.cold);
    comptime requireClientShape(@TypeOf(self));
    const received = try clientReceiveControlInPlace(
        self,
        content_type,
        content,
        &retired.rx,
    );
    return switch (received) {
        .application_data => |data| .{ .application_data = data },
        .key_update => |request| if (request == .update_requested) blk: {
            const response = try clientSendKeyUpdateInPlace(
                self,
                out,
                .update_not_requested,
                &retired.tx,
            );
            break :blk .{ .key_update = .{ .response = response, .rx = true, .tx = true } };
        } else .{ .key_update = .{ .response = null, .rx = true, .tx = false } },
        .new_session_ticket => |ticket| .{ .new_session_ticket = ticket },
        .none => .none,
        .closed => .closed,
    };
}

noinline fn clientHandleConnectedControl(
    self: anytype,
    content_type: frame.ContentType,
    content: []u8,
    out: []u8,
) (ClientReceiveError || SendError)!Event {
    @branchHint(.cold);
    comptime requireClientShape(@TypeOf(self));
    var staged = self.*;
    defer crypto.secureZero(u8, mem.asBytes(&staged));
    var retired: ClientConnectedRetired = .{};
    const event = clientHandleConnectedPlaintext(
        &staged,
        content_type,
        content,
        out,
        &retired,
    ) catch |err| {
        retired.secureZeroMovedFrom();
        if (retired.rx != null) staged.rx.deinit();
        if (retired.tx != null) staged.tx.deinit();
        if (err == error.PeerAlert)
            clientLastAlertPtr(self).* = clientLastAlertPtr(&staged).*;
        return err;
    };
    retired.deinit();
    self.* = staged;
    return event;
}

/// The client's connected handleRecord path: receive one record and, for an
/// inbound update_requested KeyUpdate, produce the response record in `out`
/// (RFC 8446 §4.6.3), encrypted under the old TX key.
pub fn clientHandleConnected(
    self: anytype,
    record: []u8,
    out: []u8,
) (ClientReceiveError || SendError)!Event {
    comptime requireClientShape(@TypeOf(self));
    assertConnected(self);
    const saved_seq = self.rx.seq;
    errdefer self.rx.seq = saved_seq;
    const dec = try decryptProtected(&self.rx, record);
    if (dec.content_type == .application_data) {
        if (clientHasReassemblyFragment(self)) return error.UnexpectedMessage;
        clientProvideApplicationData(self, dec.content);
        return .{ .application_data = dec.content };
    }
    return clientHandleConnectedControl(self, dec.content_type, dec.content, out);
}

/// Serialize and encrypt one alert under the current TX key. close_notify is
/// warning-level; every other description is fatal (RFC 8446 §6.1, §6.2).
pub fn sendEstablishedAlert(
    self: anytype,
    description: alert.Description,
    out: []u8,
) AlertError![]const u8 {
    comptime requireHandshakeShape(@TypeOf(self));
    if (self.pending_write.isPending()) return error.PendingWrite;
    var msg: [2]u8 = undefined;
    const level: alert.Level = if (description == .close_notify) .warning else .fatal;
    _ = alert.encode(&msg, level, description) catch unreachable;
    const record = try self.tx.encrypt(.alert, &msg, out);
    self.pending_write.mark();
    return record;
}

/// RFC 8446 §4 — handshake message type. Open enum: unrecognized values pass
/// through the reader untouched; the state machine decides what is unexpected.
pub const Type = enum(u8) {
    client_hello = 0x01,
    server_hello = 0x02,
    end_of_early_data = 0x05,
    new_session_ticket = 0x04,
    encrypted_extensions = 0x08,
    certificate_request = 0x0d,
    certificate = 0x0b,
    certificate_verify = 0x0f,
    finished = 0x14,
    key_update = 0x18,
    message_hash = 0xfe,
    _,
};

/// RFC 8446 §4.6.3 — whether the KeyUpdate recipient must respond with its own.
pub const KeyUpdateRequest = enum(u8) {
    update_not_requested = 0,
    update_requested = 1,
};

pub const KeyUpdateObligation = enum(u8) {
    none,
    response_owed,
};

/// Iterates handshake messages packed into one decrypted record payload.
pub const Reader = struct {
    r: wire.Reader,

    pub const Message = struct {
        type: Type,
        /// Full message including the 4-byte handshake header. This is what
        /// feeds the transcript hash.
        raw: []const u8,
    };

    pub fn init(buf: []const u8) Reader {
        return .{ .r = .init(buf) };
    }

    /// Return the next complete handshake message, or null when the payload is
    /// drained. On UnexpectedEof, `r.end` is restored to the start of the
    /// partial message so the caller can retain exactly the unfinished suffix
    /// for cross-record reassembly.
    pub fn next(self: *Reader) error{UnexpectedEof}!?Message {
        if (self.r.remaining().len == 0) return null;
        const begin = self.r.end;
        if (self.r.remaining().len < 4) {
            self.r.end = begin;
            return error.UnexpectedEof;
        }
        const msg_type = self.r.assumeRead(Type);
        const len = self.r.assumeRead(u24);
        if (self.r.remaining().len < len) {
            self.r.end = begin;
            return error.UnexpectedEof;
        }
        _ = self.r.assumeReadSlice(len);
        return .{ .type = msg_type, .raw = self.r.buffer[begin..self.r.end] };
    }
};

/// Parse a KeyUpdate handshake message (4-byte header + 1-byte request).
pub fn parseKeyUpdate(msg: []const u8) error{ UnexpectedEof, IllegalParameter }!KeyUpdateRequest {
    if (msg.len != 5) return error.UnexpectedEof;
    return std.enums.fromInt(KeyUpdateRequest, msg[4]) orelse error.IllegalParameter;
}

// RFC 8446 §4 — handshake messages use a 1-byte type and 24-bit length.
test "Reader iterates coalesced messages" {
    const buf = [_]u8{
        @backingInt(Type.encrypted_extensions), 0, 0, 1, 0xaa,
        @backingInt(Type.finished),             0, 0, 1, 0xbb,
    };
    var r: Reader = .init(&buf);
    try testing.expectEqual(Type.encrypted_extensions, (try r.next()).?.type);
    try testing.expectEqual(Type.finished, (try r.next()).?.type);
    try testing.expectEqual(@as(?Reader.Message, null), try r.next());
}

// RFC 8446 §4.6.3 — KeyUpdate request byte is the only body byte.
test "parseKeyUpdate" {
    const msg = [_]u8{ @backingInt(Type.key_update), 0, 0, 1, 1 };
    try testing.expectEqual(KeyUpdateRequest.update_requested, try parseKeyUpdate(&msg));
}

fn fuzzParseKeyUpdate(_: void, input: []const u8) !void {
    _ = parseKeyUpdate(input) catch return;
}

// RFC 8446 §4.6.3 — arbitrary KeyUpdate bytes must yield one of the two
// request values or an error, without a panic on truncation or invalid values.
test "fuzz: parseKeyUpdate handles arbitrary input" {
    const requested = [_]u8{ @backingInt(Type.key_update), 0, 0, 1, 1 };
    const not_requested = [_]u8{ @backingInt(Type.key_update), 0, 0, 1, 0 };
    const invalid_request = [_]u8{ @backingInt(Type.key_update), 0, 0, 1, 2 };
    try fuzz_compat.fuzzBytes(fuzzParseKeyUpdate, {}, .{
        .corpus = &.{ &requested, &not_requested, &invalid_request, &.{} },
    });
}
