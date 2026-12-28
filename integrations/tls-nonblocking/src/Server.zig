//! Caller-driven TLS 1.3 server transport. No socket or runtime dependency.
//! Input records decrypt in place. One output record bounds TX backpressure.

const std = @import("std");
const assert = std.debug.assert;
const EnumSet = std.EnumSet;

const tls = @import("tls");
const alert = tls.alert;
const frame = tls.frame;
const RecordBuffer = tls.RecordBuffer;
const Handshake = tls.ServerHandshake;

const Server = @This();

/// Listener-wide configuration. It is safe to copy and reuse for every accept.
/// Credentials are pre-validated by `Handshake.Credentials.init`; their DER and
/// signer storage are borrowed only until each in-flight handshake completes.
/// ALPN configuration remains borrowed because established slots retain its
/// selected protocol slice.
pub const Options = struct {
    handshake: Handshake.ServerConfig = .{},
    /// Shared slow-path storage for legal records larger than a small RX ring.
    /// The pool and its slots remain caller-owned and must outlive every user.
    /// A slot is acquired only once a connection's small ring is full, so a
    /// 5-byte pre-auth header alone holds nothing; a peer that fills the ring
    /// with an oversized record's prefix can still hold one slot until the
    /// record completes, is consumed, or the connection is torn down. Callers
    /// must enforce a per-connection read/handshake deadline (abort or tear
    /// down stalled connections) so unauthenticated peers cannot pin slots
    /// indefinitely.
    overflow_pool: ?*OverflowPool = null,
    /// Number of NewSessionTicket opportunities to yield via `Event.issue_ticket`
    /// after client Finished and before extraction releases `HandshakeScratch`.
    /// Default 0 emits no tickets and keeps `handshake_complete` immediate.
    issue_tickets: u8 = 0,
};

/// One slot per concurrent handshake, not per established connection. Server
/// releases the engine and all flight storage at handshake_complete so the
/// caller can reuse the slot.
pub const HandshakeScratch = struct {
    /// Shared handshake storage whose regions are never live together:
    /// - `storage[0..ch_reassembly_buffer_size]`: fragmented ClientHello in
    ///   `wait_ch`, then the client flight in `wait_client_finished`;
    /// - `storage[ch_reassembly_buffer_size..]`: ServerHello or
    ///   HelloRetryRequest output while the ClientHello is still being read;
    /// - `storage[0..max_fragmented_flight_out_len]`: fragmented server
    ///   flight and NewSessionTicket output only while reassembly is empty.
    storage: [shared_storage_len]u8 = undefined,
    hs: Handshake = undefined,
    /// Leaf public key retained between client Certificate and
    /// CertificateVerify when `client_auth` is enabled.
    leaf_key: [Handshake.leaf_key_storage_len]u8 = undefined,
    /// Remaining ticket issuance opportunities before extraction.
    tickets_remaining: u8 = 0,
    /// Prepared ticket PSK awaiting `sendSessionTicket` or `skipSessionTicket`.
    pending_ticket: ?Handshake.TicketPsk = null,

    pub const shared_storage_len = Handshake.ch_reassembly_buffer_size +
        Handshake.max_server_hello_out_len;

    comptime {
        // The flight and ticket region must not reach the ServerHello response
        // region; the two phases are separated by draining pending_send first.
        assert(Handshake.max_fragmented_flight_out_len <= Handshake.ch_reassembly_buffer_size);
    }

    pub const init: HandshakeScratch = .{};

    fn reassembly(self: *HandshakeScratch) []u8 {
        return self.storage[0..Handshake.ch_reassembly_buffer_size];
    }

    /// ServerHello or HelloRetryRequest output region, disjoint from the
    /// ClientHello reassembly region while the message is still being read.
    fn clientHelloOut(self: *HandshakeScratch) []u8 {
        return self.storage[Handshake.ch_reassembly_buffer_size..];
    }

    /// Server flight and ticket output region, valid only while reassembly
    /// holds no buffered bytes.
    fn flightOut(self: *HandshakeScratch) []u8 {
        return self.storage[0..Handshake.max_fragmented_flight_out_len];
    }
};

fn disjoint(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return true;
    const a_start = @intFromPtr(a.ptr);
    const b_start = @intFromPtr(b.ptr);
    return a_start + a.len <= b_start or b_start + b.len <= a_start;
}

/// One caller-owned contiguous record slot. The pool changes only `state`;
/// plaintext erasure remains the caller's responsibility, as with `Buffers`.
pub const OverflowSlot = struct {
    pub const State = enum { free, in_use };

    storage: [RecordBuffer.min_storage]u8 = undefined,
    records: RecordBuffer = .empty,
    state: OverflowSlot.State = .free,
};

/// Fixed-capacity overflow storage shared by connections. No method allocates.
pub const OverflowPool = struct {
    slots: []OverflowSlot,

    pub fn init(slots: []OverflowSlot) OverflowPool {
        for (slots) |*slot| slot.* = .{};
        return .{ .slots = slots };
    }

    fn acquire(self: *OverflowPool) ?*OverflowSlot {
        for (self.slots) |*slot| {
            if (slot.state != .free) continue;
            slot.state = .in_use;
            slot.records = .init(&slot.storage);
            return slot;
        }
        return null;
    }

    fn release(self: *OverflowPool, slot: *OverflowSlot) void {
        for (self.slots) |*candidate| {
            if (candidate != slot) continue;
            assert(slot.state == .in_use);
            slot.records = .empty;
            slot.state = .free;
            return;
        }
        unreachable;
    }
};

/// All working buffers must be disjoint, including handshake reassembly storage.
pub const Buffers = struct {
    /// At least RecordBuffer.min_limited_storage. Records larger than this
    /// storage use Options.overflow_pool or fail with RecordExceedsStorage.
    record: []u8,
    /// Empty when every write supplies scratch; otherwise at least
    /// RecordLayer.overhead + 1. Holds at most one outbound application record.
    out: []u8,
};

pub const InitError =
    Handshake.ConfigError ||
    Handshake.CredentialError ||
    error{ MissingCredentials, BufferTooSmall };
pub const TicketError = Handshake.TicketSendError || error{ Closed, NoPendingTicket };
pub const TicketResult = enum {
    /// NewSessionTicket encrypted into scratch output; drain via `next()`.
    queued,
    /// Peer's RFC 8449 record_size_limit cannot fit the ticket in one record;
    /// the prepared ticket was discarded cleanly without failing the session.
    skipped_record_limit,
};
pub const Error = tls.errors.HandshakeError || RecordBuffer.NextError ||
    Handshake.SendError || Handshake.AlertError || error{ Closed, HandshakeIncomplete, WouldBlock };

pub const State = enum { handshaking, connected, failed, closed };

pub const Event = union(enum) {
    /// Metadata for a pending NewSessionTicket opportunity. Borrowed until
    /// `sendSessionTicket`, `skipSessionTicket`, or the next `next()` (which
    /// implicitly discards and wipes the prepared `TicketPsk`).
    pub const IssueTicket = struct {
        psk: *const Handshake.TicketPsk,
        server_name: ?[]const u8,
        alpn: ?[]const u8,
    };

    /// No complete input record remains. Output can still need a socket write.
    need_input,
    /// A legal record exceeds the small RX ring and every overflow slot is
    /// busy. Retry after another connection releases its slot; bytes are intact.
    need_overflow_buffer,
    /// Drain sendBuffer(), then call next() again without a readiness wait.
    need_output,
    /// One control or fragmented record advanced the protocol. Call next().
    progress,
    /// Client Finished authenticated and `Options.issue_tickets` requested a
    /// ticket before extraction. Seal into caller storage (disjoint from
    /// `HandshakeScratch` storage) and call `sendSessionTicket()` or
    /// `skipSessionTicket()`. Calling `next()` directly skips and wipes it.
    issue_ticket: IssueTicket,
    /// The client Finished authenticated and any requested tickets drained.
    /// `HandshakeScratch` is released. Check selectedAlpn() before use.
    handshake_complete,
    /// Borrowed until consumeApplication() releases every byte.
    application_data: []const u8,
    /// PSK-authorized 0-RTT bytes, NOT authenticated by the client Finished.
    /// Only a caller that supplies replay policy can enable this via psk_lookup.
    early_data: []const u8,
    /// RX already changed keys. The driver queues any required TX response.
    key_update: Handshake.KeyUpdateRequest,
    close_notify,
    /// close_notify already ended RX. TX can remain open (RFC 8446 §6.1).
    closed,
};

const Flag = enum { input_ended, rx_closed, tx_closed, resumed };
const ApplicationKind = enum { regular, early };
const control_record_storage = frame.header_len + 5 + 1 + 16;

/// Non-null while the handshaking arm owns `scratch.hs`; null once the
/// compact session has replaced it.
scratch: ?*HandshakeScratch,
session: tls.EstablishedSession,
alpn: ?[]const u8,
/// SHA-256 of the authenticated client leaf, captured before extraction.
client_fingerprint: ?tls.certificate.Fingerprint,
records: RecordBuffer,
out: []u8,
control_out: [control_record_storage]u8,
overflow_pool: ?*OverflowPool,
overflow: ?*OverflowSlot,
pending_send: []const u8,
/// Offset and length of pending plaintext inside the active input storage.
pending_app_start: u32,
pending_app_len: u16,
application_kind: ApplicationKind,
state: State,
flags: EnumSet(Flag),
failure: ?Error,
fatal_alert: ?alert.Description,

/// Initialize in its final slot with one connection's fresh keys and storage.
/// This performs no handshake or transport I/O. A failed init acquires no resources.
/// Call deinit only after successful init. Config.reassembly must be null;
/// scratch supplies it. The caller erases scratch and client_cert_buffer.
pub fn init(
    self: *Server,
    options: *const Options,
    scratch: *HandshakeScratch,
    config: Handshake.Config,
    buffers: Buffers,
) InitError!void {
    if (options.handshake.credentials == .none) return error.MissingCredentials;
    try options.handshake.validate(&config.keypairs);
    if (buffers.record.len < RecordBuffer.min_limited_storage) return error.BufferTooSmall;
    if (buffers.out.len != 0 and buffers.out.len < tls.RecordLayer.overhead + 1)
        return error.BufferTooSmall;
    assert(config.reassembly == null);
    assert(config.leaf_key_storage == null);
    var handshake_config = config;
    handshake_config.reassembly = scratch.reassembly();
    handshake_config.leaf_key_storage = &scratch.leaf_key;
    scratch.hs = .init(options.handshake, handshake_config);
    scratch.tickets_remaining = options.issue_tickets;
    scratch.pending_ticket = null;
    self.* = .{
        .scratch = scratch,
        .session = undefined,
        .alpn = null,
        .client_fingerprint = null,
        .records = .initLimited(buffers.record),
        .out = buffers.out,
        .control_out = undefined,
        .overflow_pool = options.overflow_pool,
        .overflow = null,
        .pending_send = &.{},
        .pending_app_start = 0,
        .pending_app_len = 0,
        .application_kind = .regular,
        .state = .handshaking,
        .flags = .empty,
        .failure = null,
        .fatal_alert = null,
    };
}

fn completeEngineWrite(self: *Server) void {
    if (self.scratch) |scratch| return scratch.hs.completeWrite();
    self.session.completeWrite();
}

fn hasPendingKeyUpdateResponse(self: *const Server) bool {
    if (self.scratch) |scratch| return scratch.hs.hasPendingKeyUpdateResponse();
    return self.session.hasPendingKeyUpdateResponse();
}

/// RFC 8446 §5.5 — true when the TX key is one record away from its AEAD
/// usage limit, so a KeyUpdate(update_not_requested) precedes the next
/// application-data record.
fn engineKeyUpdateDue(self: *const Server) bool {
    if (self.scratch) |scratch| {
        return scratch.hs.isConnected() and scratch.hs.txKeyUpdateDue();
    }
    return self.session.txKeyUpdateDue();
}

fn engineSendKeyUpdate(
    self: *Server,
    out: []u8,
    request: Handshake.KeyUpdateRequest,
) Handshake.SendError![]const u8 {
    if (self.scratch) |scratch| return scratch.hs.sendKeyUpdate(out, request);
    return self.session.sendKeyUpdate(out, request);
}

fn maxOutboundPlaintext(self: *const Server) usize {
    if (self.scratch) |scratch| return scratch.hs.maxOutboundPlaintext();
    return self.session.maxOutboundPlaintext();
}

fn engineSendApplicationData(
    self: *Server,
    plaintext: []const u8,
    out: []u8,
) Handshake.SendError![]u8 {
    if (self.scratch) |scratch| return scratch.hs.sendApplicationData(plaintext, out);
    return self.session.sendApplicationData(plaintext, out);
}

fn engineSendAlert(
    self: *Server,
    description: alert.Description,
    out: []u8,
) Handshake.AlertError![]const u8 {
    if (self.scratch) |scratch| return scratch.hs.sendAlert(description, out);
    return self.session.sendAlert(description, out);
}

/// Release backend state and inline secrets. Does not erase borrowed buffers.
/// No operation can overlap this call. Repeated deinit calls are harmless.
// ziglint-ignore: Z030 -- closed is an initialized tombstone for idempotent teardown.
pub fn deinit(self: *Server) void {
    if (self.state == .closed) return;
    self.clearPendingTicket();
    if (self.scratch) |scratch| {
        scratch.hs.deinit();
        self.scratch = null;
    } else {
        self.session.deinit();
    }
    self.pending_send = &.{};
    self.pending_app_start = 0;
    self.pending_app_len = 0;
    self.releaseOverflow();
    self.fatal_alert = null;
    self.state = .closed;
}

/// Destination for a nonblocking socket read. An empty slice is backpressure,
/// not transport EOF. Plaintext must be consumed before input storage can move.
pub fn receiveBuffer(self: *Server) []u8 {
    if (self.state == .failed or self.state == .closed) return &.{};
    if (self.flags.contains(.input_ended) or self.flags.contains(.rx_closed)) return &.{};
    if (self.pending_app_len != 0) return &.{};
    const records = self.inputRecords();
    const destination = records.writable();
    if (self.overflow == null) return destination;
    const total = records.pendingRecordLen() catch return destination;
    if (total) |len| {
        const remaining = @as(usize, len) - records.bufferedBytes().len;
        return destination[0..@min(destination.len, remaining)];
    }
    return destination;
}

/// Commit bytes written into the last receiveBuffer(). Zero commits no bytes.
pub fn received(self: *Server, n: usize) void {
    assert(self.state == .handshaking or self.state == .connected);
    assert(!self.flags.contains(.input_ended));
    assert(!self.flags.contains(.rx_closed));
    assert(self.pending_app_len == 0);
    self.inputRecords().advance(n);
}

/// Report transport EOF. next() drains buffered records and plaintext first.
/// Without close_notify it then fails with UnexpectedEof, including mid-handshake.
pub fn endInput(self: *Server) void {
    self.flags.insert(.input_ended);
}

/// Wire bytes ready for a nonblocking socket write. EAGAIN consumes nothing.
/// The slice remains valid until sent(), deinit(), or a fatal peer alert.
pub fn sendBuffer(self: *const Server) []const u8 {
    return self.pending_send;
}

/// Acknowledge only bytes the transport accepted. Partial writes retain the tail.
/// The core TX latch clears only after the final byte. Call next() after a drain.
pub fn sent(self: *Server, n: usize) void {
    assert(n <= self.pending_send.len);
    if (n == 0) return;
    self.pending_send = self.pending_send[n..];
    if (self.pending_send.len == 0) self.completeEngineWrite();
}

/// Release plaintext from the most recent application_data or early_data event.
/// Partial consumption pins the remainder for a later application event.
pub fn consumeApplication(self: *Server, n: usize) void {
    assert(n <= self.pending_app_len);
    self.pending_app_start += @intCast(n);
    self.pending_app_len -= @intCast(n);
    if (self.pending_app_len == 0) {
        self.pending_app_start = 0;
        self.releaseOverflow();
    }
}

/// An established, fully drained connection can return both transport buffers
/// to its caller. The compact session and small inline control buffer remain.
pub fn canDetachBuffers(self: *const Server) bool {
    return self.state != .closed and
        self.scratch == null and
        self.pending_send.len == 0 and
        self.pending_app_len == 0 and
        self.records.isEmpty() and
        self.overflow == null;
}

/// Release caller RX/TX storage while idle. Any partial record or pending
/// plaintext makes this a programmer error; test canDetachBuffers() first.
pub fn detachBuffers(self: *Server) Buffers {
    assert(self.canDetachBuffers());
    const buffers: Buffers = .{ .record = self.records.detach(), .out = self.out };
    self.out = &.{};
    return buffers;
}

/// Attach fresh storage after an idle detach. The sizes may differ from the
/// previous pair, including an empty permanent TX buffer for scratch writes.
pub fn attachBuffers(self: *Server, buffers: Buffers) InitError!void {
    assert(self.records.storage.len == 0);
    assert(self.out.len == 0);
    if (buffers.record.len < RecordBuffer.min_limited_storage) return error.BufferTooSmall;
    if (buffers.out.len != 0 and buffers.out.len < tls.RecordLayer.overhead + 1)
        return error.BufferTooSmall;
    self.records = .initLimited(buffers.record);
    self.out = buffers.out;
}

pub fn isConnected(self: *const Server) bool {
    return self.state == .connected;
}

/// True when the authenticated handshake resumed via a session ticket PSK
/// (false for full handshakes, external PSKs, or unauthenticated sessions).
pub fn isResumed(self: *const Server) bool {
    if (self.state == .closed or self.state == .failed) return false;
    if (self.scratch) |scratch| return scratch.hs.isConnected() and scratch.hs.isResumed();
    return self.flags.contains(.resumed);
}

/// Queue a sealed NewSessionTicket for the active `Event.issue_ticket`.
/// `params.ticket` must live in caller storage disjoint from `HandshakeScratch`.
/// On `.queued`, call `next()` to drain output before extraction completes.
pub fn sendSessionTicket(
    self: *Server,
    params: Handshake.TicketParams,
) TicketError!TicketResult {
    if (self.state == .closed or self.state == .failed) return error.Closed;
    const scratch = self.scratch orelse return error.NoPendingTicket;
    if (scratch.pending_ticket == null) return error.NoPendingTicket;
    assert(self.pending_send.len == 0);
    assert(scratch.hs.ch_buf.len == 0);
    assert(scratch.hs.fin_fallback.len == 0);
    assert(disjoint(params.ticket, &scratch.storage));
    const prepared = &scratch.pending_ticket.?;
    const out = scratch.flightOut();
    const record = scratch.hs.sendNewSessionTicket(prepared, params, out) catch |err| {
        if (err == error.PlaintextTooLarge) {
            scratch.hs.discardTicketPsk(prepared) catch unreachable;
            scratch.pending_ticket = null;
            scratch.tickets_remaining = 0;
            return .skipped_record_limit;
        }
        return err;
    };
    prepared.secureZero();
    scratch.pending_ticket = null;
    if (scratch.tickets_remaining > 0) scratch.tickets_remaining -= 1;
    self.pending_send = record;
    return .queued;
}

/// Decline the active `Event.issue_ticket` and wipe its prepared `TicketPsk`.
pub fn skipSessionTicket(self: *Server) void {
    if (self.state == .closed or self.state == .failed) return;
    const scratch = self.scratch orelse return;
    if (scratch.pending_ticket) |*prepared| {
        scratch.hs.discardTicketPsk(prepared) catch prepared.secureZero();
        scratch.pending_ticket = null;
        if (scratch.tickets_remaining > 0) scratch.tickets_remaining -= 1;
    }
}

/// Null before the authenticated handshake_complete event, or without ALPN.
pub fn selectedAlpn(self: *const Server) ?[]const u8 {
    return if (self.isConnected()) self.alpn else null;
}

/// SHA-256 of the authenticated client leaf DER. Null before connection,
/// after an empty optional client Certificate, and after PSK authentication.
pub fn clientCertificateFingerprint(self: *const Server) ?tls.certificate.Fingerprint {
    return if (self.isConnected()) self.client_fingerprint else null;
}

/// Exact peer alert behind PeerAlert. No response alert is sent to that peer.
pub fn lastPeerAlert(self: *const Server) ?alert.Alert {
    if (self.state == .closed) return null;
    if (self.scratch) |scratch| return scratch.hs.lastPeerAlert();
    return self.session.lastPeerAlert();
}

/// Process at most one input record. No internal loop can monopolize a slot.
/// Call again after progress, handshake_complete, key_update, or a buffer drain.
/// At need_input, watch readability and also writability if sendBuffer is nonempty.
/// Fatal errors latch permanently. PeerAlert discards output: close the socket.
/// For local errors, drain output and call next() again for a best-effort alert.
/// Abandon the socket if the caller's write deadline expires.
pub fn next(self: *Server) Error!Event {
    if (self.state == .closed) return error.Closed;
    if (self.failure) |err| {
        self.prepareFatalAlert();
        return err;
    }
    // An echo caller can retain RX until write() succeeds. Service owed TX first.
    if (self.state == .handshaking) {
        if (self.pending_send.len != 0) return .need_output;
        const scratch = self.scratch.?;
        // Calling next() without answering issue_ticket explicitly discards and
        // wipes the prepared TicketPsk so misuse cannot wedge or leak secrets.
        if (scratch.pending_ticket != null) self.skipSessionTicket();
        const hs = &scratch.hs;
        if (hs.isConnected()) return self.finishHandshake();
        if (hs.needsServerFlight()) {
            assert(hs.ch_buf.len == 0);
            assert(hs.fin_fallback.len == 0);
        }
        if (hs.sendServerFlight(scratch.flightOut()) catch |err| return self.fail(err)) |bytes| {
            self.pending_send = bytes;
            return .need_output;
        }
    } else if (self.pending_send.len == 0 and !self.flags.contains(.tx_closed)) {
        if (self.hasPendingKeyUpdateResponse() or self.engineKeyUpdateDue()) {
            const response = self.engineSendKeyUpdate(
                &self.control_out,
                .update_not_requested,
            ) catch |err| return self.fail(err);
            self.pending_send = response;
            return .need_output;
        }
    }
    if (self.pending_app_len != 0) return self.applicationEvent();
    if (self.flags.contains(.rx_closed)) return .closed;
    const record = (self.inputRecords().next() catch |err| {
        if (err == error.RecordExceedsStorage) {
            // A legal record larger than the small ring. Acquire an overflow
            // slot only once the small ring is full: a peer-supplied 5-byte
            // header alone must not pin a shared slot before any body arrives.
            // A peer that does fill the ring can still hold a slot until the
            // record completes or the caller's connection deadline expires.
            if (self.overflow == null and self.records.writable().len != 0) {
                if (self.flags.contains(.input_ended)) {
                    self.failure = error.UnexpectedEof;
                    self.state = .failed;
                    self.releaseOverflow();
                    return error.UnexpectedEof;
                }
                return .need_input;
            }
            return self.startOverflow();
        }
        return self.fail(err);
    }) orelse {
        if (self.flags.contains(.input_ended)) {
            // EOF is a transport truncation, not a peer protocol error to answer.
            self.failure = error.UnexpectedEof;
            self.state = .failed;
            self.releaseOverflow();
            return error.UnexpectedEof;
        }
        return .need_input;
    };
    const event = if (self.state == .handshaking)
        try self.handshakeRecord(record)
    else
        try self.connectedRecord(record);
    self.releaseOverflow();
    return event;
}

/// Encrypt one fragment, up to the negotiated RFC 8449 outbound limit.
/// WouldBlock accepts nothing: drain output and call next() for any owed
/// KeyUpdate or an automatic KeyUpdate before the AEAD usage limit
/// (RFC 8446 §5.5). Input is copied once into the record payload for
/// encryption, never retained.
pub fn write(self: *Server, plaintext: []const u8) Error!usize {
    return self.writeWithScratch(plaintext, self.out);
}

/// Encrypt into caller scratch borrowed by pending_send until sent() drains it.
/// The accepted fragment is bounded by both RFC 8449 and scratch capacity.
pub fn writeWithScratch(self: *Server, plaintext: []const u8, scratch: []u8) Error!usize {
    try self.checkWrite();
    if (plaintext.len == 0) return 0;
    if (scratch.len < tls.RecordLayer.overhead + 1) return error.BufferTooShort;
    if (self.engineKeyUpdateDue()) {
        // Queue KeyUpdate(update_not_requested) under the old key; plaintext
        // was not accepted. The caller drains sendBuffer() and retries.
        self.pending_send = self.engineSendKeyUpdate(
            &self.control_out,
            .update_not_requested,
        ) catch |err| return self.fail(err);
        return error.WouldBlock;
    }
    const capacity = scratch.len - tls.RecordLayer.overhead;
    const n = @min(plaintext.len, @min(self.maxOutboundPlaintext(), capacity));
    self.pending_send = self.engineSendApplicationData(plaintext[0..n], scratch) catch |err|
        return self.fail(err);
    return n;
}

/// Queue close_notify after all accepted application bytes. Does not close a fd.
/// WouldBlock requires an output drain and next(), then a retry. RX stays open.
pub fn closeWrite(self: *Server) Error!void {
    if (self.flags.contains(.tx_closed)) return;
    try self.checkWrite();
    self.pending_send = self.engineSendAlert(.close_notify, &self.control_out) catch |err|
        return self.fail(err);
    self.flags.insert(.tx_closed);
}

fn checkWrite(self: *const Server) Error!void {
    if (self.failure) |err| return err;
    switch (self.state) {
        .closed, .failed => return error.Closed,
        .handshaking => return error.HandshakeIncomplete,
        .connected => {},
    }
    if (self.flags.contains(.tx_closed)) return error.Closed;
    if (self.pending_send.len != 0) return error.WouldBlock;
    if (self.hasPendingKeyUpdateResponse()) return error.WouldBlock;
}

fn handshakeRecord(self: *Server, record: []u8) Error!Event {
    assert(self.pending_send.len == 0);
    const scratch = self.scratch.?;
    const hs = &scratch.hs;
    // `clientHelloOut()` sits after the ClientHello reassembly region, so
    // ServerHello/HelloRetryRequest output cannot overwrite the message being
    // parsed. `wait_client_finished` ignores this output slice.
    const event = hs.handleRecord(record, scratch.clientHelloOut()) catch |err|
        return self.fail(err);
    return switch (event) {
        .write => |bytes| blk: {
            self.pending_send = bytes;
            break :blk .need_output;
        },
        .none => blk: {
            if (hs.isConnected()) break :blk self.finishHandshake();
            break :blk .progress;
        },
        .application_data => |bytes| self.application(bytes, .early),
        // close_notify cannot authenticate an incomplete handshake.
        .closed => self.fail(error.UnexpectedEof),
        // Tickets are server-issued (RFC 8446 §4.6.1), so the engine never
        // reports one to this role.
        .key_update, .new_session_ticket => self.fail(error.UnexpectedRecord),
    };
}

fn finishHandshake(self: *Server) Event {
    const scratch = self.scratch.?;
    const hs = &scratch.hs;
    assert(hs.isConnected());
    assert(scratch.pending_ticket == null);
    if (scratch.tickets_remaining > 0 and hs.canIssueTicket()) {
        if (hs.deriveTicketPsk()) |psk| {
            scratch.pending_ticket = psk;
            return .{ .issue_ticket = .{
                .psk = &scratch.pending_ticket.?,
                .server_name = hs.clientServerName(),
                .alpn = hs.selectedAlpnProtocol(),
            } };
        } else |_| {
            scratch.tickets_remaining = 0;
        }
    }
    self.establish();
    return .handshake_complete;
}

fn establish(self: *Server) void {
    const scratch = self.scratch.?;
    const hs = &scratch.hs;
    assert(hs.isConnected());
    assert(scratch.pending_ticket == null);
    const alpn = hs.selectedAlpnProtocol();
    const resumed = hs.isResumed();
    const fingerprint = hs.clientCertificateFingerprint();
    // The authenticated husk must not retain the caller's trust bundle or a
    // credential generation after the compact session has moved the keys out.
    hs.core.client_auth.verification.bundle = null;
    self.session = hs.extractEstablished();
    hs.deinit();
    scratch.tickets_remaining = 0;
    self.scratch = null;
    self.alpn = alpn;
    self.client_fingerprint = fingerprint;
    if (resumed) self.flags.insert(.resumed);
    self.state = .connected;
}

fn clearPendingTicket(self: *Server) void {
    const scratch = self.scratch orelse return;
    if (scratch.pending_ticket) |*prepared| {
        prepared.secureZero();
        scratch.pending_ticket = null;
    }
    scratch.tickets_remaining = 0;
}

fn connectedRecord(self: *Server, record: []u8) Error!Event {
    assert(self.scratch == null);
    const session = &self.session;
    const event = session.receive(record) catch |err| return self.fail(err);
    return switch (event) {
        .none => .progress,
        .application_data => |bytes| self.application(bytes, .regular),
        .key_update => |request| .{ .key_update = request },
        .new_session_ticket => self.fail(error.UnexpectedRecord),
        .closed => blk: {
            self.flags.insert(.rx_closed);
            break :blk .close_notify;
        },
    };
}

fn application(self: *Server, bytes: []const u8, kind: ApplicationKind) Event {
    if (bytes.len == 0) return .progress;
    assert(bytes.len <= std.math.maxInt(u16));
    const storage = self.inputStorage();
    const base = @intFromPtr(storage.ptr);
    const start = @intFromPtr(bytes.ptr);
    assert(start >= base);
    assert(start - base <= std.math.maxInt(u32));
    assert(start + bytes.len <= base + storage.len);
    self.pending_app_start = @intCast(start - base);
    self.pending_app_len = @intCast(bytes.len);
    self.application_kind = kind;
    return self.applicationEvent();
}

fn pendingApplication(self: *const Server) []const u8 {
    const storage = self.inputStorage();
    assert(self.pending_app_start <= storage.len);
    assert(@as(usize, self.pending_app_start) + self.pending_app_len <= storage.len);
    return storage[self.pending_app_start..][0..self.pending_app_len];
}

fn inputStorage(self: *const Server) []const u8 {
    if (self.overflow) |slot| return slot.storage[0..];
    return self.records.storage;
}

fn applicationEvent(self: *const Server) Event {
    return switch (self.application_kind) {
        .regular => .{ .application_data = self.pendingApplication() },
        .early => .{ .early_data = self.pendingApplication() },
    };
}

fn inputRecords(self: *Server) *RecordBuffer {
    return if (self.overflow) |slot| &slot.records else &self.records;
}

/// Move a full small-ring prefix into a pooled contiguous slot so an
/// oversized legal record can be assembled and decrypted in place. Callers
/// must bound connection lifetime with a deadline: a peer that fills the ring
/// first can hold a slot until the record completes or teardown releases it.
fn startOverflow(self: *Server) Error!Event {
    assert(self.overflow == null);
    const pool = self.overflow_pool orelse return self.fail(error.RecordExceedsStorage);
    const slot = pool.acquire() orelse return .need_overflow_buffer;
    const prefix = self.records.bufferedBytes();
    assert(prefix.len >= frame.header_len);
    assert(prefix.len <= self.records.storage.len);
    // Native and every libcrypto-family backend expose contiguous one-shot
    // AEAD. A record larger than the ring therefore needs this one bounded
    // copy into pooled contiguous storage before in-place decryption.
    @memcpy(slot.records.writable()[0..prefix.len], prefix);
    slot.records.advance(prefix.len);
    self.records.reset();
    self.overflow = slot;
    return .progress;
}

fn releaseOverflow(self: *Server) void {
    if (self.pending_app_len != 0) return;
    const slot = self.overflow orelse return;
    const pool = self.overflow_pool.?;
    self.overflow = null;
    pool.release(slot);
}

fn fail(self: *Server, err: Error) Error {
    self.clearPendingTicket();
    self.failure = err;
    self.state = .failed;
    self.pending_app_start = 0;
    self.pending_app_len = 0;
    self.releaseOverflow();
    if (err == error.PeerAlert) {
        // RFC 8446 §6.2: abort without any further output, even a pending tail.
        self.pending_send = &.{};
    } else {
        self.fatal_alert = alert.alertForError(err);
        self.prepareFatalAlert();
    }
    return err;
}

fn prepareFatalAlert(self: *Server) void {
    if (self.pending_send.len != 0 or self.flags.contains(.tx_closed)) return;
    const description = self.fatal_alert orelse return;
    self.fatal_alert = null;
    // A two-byte alert fits the inline control slot in every state, and the
    // slot is disjoint from shared handshake storage.
    self.pending_send = self.engineSendAlert(description, &self.control_out) catch return;
}
