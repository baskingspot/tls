//! Stateful model-based handshake fuzzing for RFC 8446 Appendix A, §4.2.10,
//! §4.4.4, §4.5, §4.6.1, §4.6.3, §5.2, and §5.3. The oracle independently
//! tracks both transcripts and rejects pre-Finished plaintext, stale early
//! keys, pending-write violations, sequence regressions, and partial rollback.

const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;
const assert = std.debug.assert;
const print = std.debug.print;
const hashInt = std.hash.int;
const mem = std.mem;
const testing = std.testing;
const Smith = testing.Smith;

const fixtures = @import("fixtures");

const PendingWrite = @import("../pending_write.zig").PendingWrite;
const tls = @import("../root.zig");
const CipherSuite = tls.CipherSuite;
const ClientHandshake = tls.ClientHandshake;
const Event = ClientHandshake.Event;
const KeyUpdateRequest = ClientHandshake.KeyUpdateRequest;
const SessionTicket = ClientHandshake.SessionTicket;
const frame = tls.frame;
const handshake = tls.handshake;
const NamedGroup = tls.kex.NamedGroup;
const KeyPairs = tls.KeyPairs;
const RecordLayer = tls.RecordLayer;
const ServerHandshake = tls.ServerHandshake;
const PskEntry = ServerHandshake.PskEntry;
const PskQuery = ServerHandshake.PskQuery;
const signature = tls.signature;
const Suite = @import("../suite_state.zig").Suite;
const peer_layer = @import("peer_layer.zig");

const max_ops = 64;
const max_garbage_len = 64;
const max_wire_len = ClientHandshake.max_out_len;
const max_flight_len = 2 * max_wire_len;
const ticket_alpn = "proto-a";
const mismatched_ticket_alpn = "proto-b";
const early_payload = "early";
const early_skip_limit: u32 = early_payload.len + 1 + tls.aead.tag_len;

const Scenario = enum {
    noop,
    full,
    /// Shipped client and server policies: the ClientHello carries the
    /// X25519MLKEM768 share first and the server answers it (#248).
    default_pq,
    hrr,
    client_auth,
    early_accept,
    early_reject,
    early_hrr,
    error_retry,
    post_handshake,

    fn needsHrr(self: Scenario) bool {
        return self == .hrr or self == .early_hrr;
    }

    fn offersEarlyData(self: Scenario) bool {
        return self == .early_accept or self == .early_reject or self == .early_hrr;
    }
};

const Op = enum {
    noop,
    start_client,
    deliver_client,
    deliver_server,
    deliver_client_malformed,
    deliver_server_malformed,
    deliver_server_short_output,
    deliver_client_fragment,
    deliver_server_fragment,
    deliver_client_reordered,
    deliver_server_reordered,
    send_server_flight,
    send_early_data,
    send_client_app,
    send_server_app,
    send_client_key_update,
    send_client_key_update_requested,
    send_server_key_update,
    send_server_key_update_requested,
    key_update_flood,
    send_server_ticket,
    send_server_ticket_burst,
    send_client_close,
    send_server_close,
    garbage_client,
    garbage_server,
    replay_client,
    replay_server,
};

const Direction = enum {
    client_to_server,
    server_to_client,

    fn opposite(self: Direction) Direction {
        return if (self == .client_to_server) .server_to_client else .client_to_server;
    }
};

const Role = enum { client, server };
const Presence = enum { absent, present };
const Completion = enum { fuzz, replay };
const OutputMode = enum { normal, empty };
const DeliveryFault = enum { none, malformed };
const HelloKind = enum { retry, final };
const Order = enum { in_order, reordered };
const Flood = enum { not_exhausted, exhausted };
const Retry = enum { not_requested, waiting, completed };

const RecordKind = enum {
    none,
    client_hello,
    server_hello,
    server_flight,
    client_flight,
    early_data,
    application_data,
    key_update,
    new_session_ticket,
    alert,
    garbage,
};

const EarlyParams = struct {
    suite: CipherSuite,
    alpn: []const u8,
    limit: u32,
    identity_index: u16,
};

const EarlyModel = union(enum) {
    not_offered,
    offered,
    accepted: EarlyParams,
    declined: EarlyParams,
};

const LayerModel = union(enum) {
    absent,
    present: struct {
        iv: [12]u8,
        sequence: u64,
        epoch: u32,
    },
};

const TranscriptRole = struct {
    hash: Sha256 = .init(.{}),
};

/// The reference model owns no engine pointers and absorbs only authenticated
/// plaintext messages supplied by the driver. Each role advances separately,
/// which makes a flight legitimately present on its sender before its receiver.
const Oracle = struct {
    scenario: Scenario,
    client_phase: Phase,
    server_phase: Phase,
    client_pending: PendingWrite,
    server_pending: PendingWrite,
    early: EarlyModel,
    retry: Retry,
    client_transcript: TranscriptRole,
    server_transcript: TranscriptRole,
    client_hello_hash: [32]u8,
    client_hello_hash_state: Presence,
    client_rx: LayerModel,
    client_tx: LayerModel,
    server_rx: LayerModel,
    server_tx: LayerModel,
    client_key_update_burst: u8,
    server_key_update_burst: u8,
    ticket_burst: u8,
    rejections: u16,
    key_update_flood: Flood,

    const Phase = enum {
        pre_handshake,
        hrr_pending,
        wait_server_flight,
        wait_client_flight,
        connected,
    };

    fn init(scenario: Scenario) Oracle {
        return .{
            .scenario = scenario,
            .client_phase = .pre_handshake,
            .server_phase = .pre_handshake,
            .client_pending = .idle,
            .server_pending = .idle,
            .early = if (scenario.offersEarlyData()) .offered else .not_offered,
            .retry = .not_requested,
            .client_transcript = .{},
            .server_transcript = .{},
            .client_hello_hash = @splat(0),
            .client_hello_hash_state = .absent,
            .client_rx = .absent,
            .client_tx = .absent,
            .server_rx = .absent,
            .server_tx = .absent,
            .client_key_update_burst = 0,
            .server_key_update_burst = 0,
            .ticket_burst = 0,
            .rejections = 0,
            .key_update_flood = .not_exhausted,
        };
    }

    fn transcript(self: *Oracle, role: Role) *Sha256 {
        return if (role == .client)
            &self.client_transcript.hash
        else
            &self.server_transcript.hash;
    }

    fn absorb(self: *Oracle, role: Role, message: []const u8) void {
        self.transcript(role).update(message);
    }

    fn absorbClientHello1(self: *Oracle, role: Role, message: []const u8) !void {
        var digest: [32]u8 = undefined;
        Sha256.hash(message, &digest, .{});
        if (self.client_hello_hash_state == .present)
            try testing.expectEqualSlices(u8, &self.client_hello_hash, &digest);
        self.client_hello_hash = digest;
        self.client_hello_hash_state = .present;
        self.absorb(role, message);
    }

    fn absorbServerClientHello(self: *Oracle, message: []const u8) !void {
        if (self.server_phase == .hrr_pending)
            self.absorb(.server, message)
        else
            try self.absorbClientHello1(.server, message);
    }

    fn absorbHrr(self: *Oracle, role: Role, message: []const u8) void {
        assert(self.client_hello_hash_state == .present);
        var prefix: [4 + Sha256.digest_length]u8 = undefined;
        prefix[0] = @backingInt(handshake.Type.message_hash);
        prefix[1] = 0;
        prefix[2] = 0;
        prefix[3] = Sha256.digest_length;
        prefix[4..].* = self.client_hello_hash;
        const target = self.transcript(role);
        target.* = .init(.{});
        target.update(&prefix);
        target.update(message);
    }

    fn absorbPrefix(
        self: *Oracle,
        role: Role,
        plaintext: []const u8,
        prefix_len: u32,
        absorbed: *u32,
    ) !void {
        assert(prefix_len <= plaintext.len);
        assert(absorbed.* <= prefix_len);
        var position = absorbed.*;
        while (prefix_len - position >= 4) {
            const body_len: u32 = (@as(u32, plaintext[position + 1]) << 16) |
                (@as(u32, plaintext[position + 2]) << 8) | plaintext[position + 3];
            if (body_len > prefix_len - position - 4) break;
            const end = position + 4 + body_len;
            self.absorb(role, plaintext[position..end]);
            position = end;
        }
        absorbed.* = position;
    }

    fn absorbMessages(self: *Oracle, role: Role, plaintext: []const u8) !void {
        var absorbed: u32 = 0;
        try self.absorbPrefix(role, plaintext, @intCast(plaintext.len), &absorbed);
        try testing.expectEqual(@as(u32, @intCast(plaintext.len)), absorbed);
    }

    fn clientStarted(self: *Oracle, message: []const u8) !void {
        try testing.expectEqual(Phase.pre_handshake, self.client_phase);
        try self.absorbClientHello1(.client, message);
        self.client_phase = .wait_server_flight;
        self.client_pending = .pending;
    }

    fn serverHello(
        self: *Oracle,
        role: Role,
        message: []const u8,
        kind: HelloKind,
    ) !void {
        if (kind == .retry) {
            self.absorbHrr(role, message);
            self.retry = .waiting;
            if (role == .client)
                self.client_phase = .hrr_pending
            else
                self.server_phase = .hrr_pending;
        } else {
            self.absorb(role, message);
            if (self.retry == .waiting) self.retry = .completed;
            if (role == .client) {
                self.client_phase = .wait_server_flight;
            } else {
                self.server_phase = .wait_client_flight;
                try self.decideEarlyData();
            }
        }
    }

    fn decideEarlyData(self: *Oracle) !void {
        if (self.early != .offered) return;
        const params: EarlyParams = .{
            .suite = .aes_128_gcm_sha256,
            .alpn = ticket_alpn,
            .limit = 1024,
            .identity_index = 0,
        };
        self.early = if (self.scenario == .early_accept)
            .{ .accepted = params }
        else
            .{ .declined = params };
    }

    fn application(
        self: *Oracle,
        direction: Direction,
        kind: RecordKind,
        data: []const u8,
    ) !void {
        if (kind == .early_data) {
            try testing.expect(self.early == .accepted);
            try testing.expect(self.server_phase != .connected);
            return;
        }
        const phase = if (direction == .client_to_server)
            self.server_phase
        else
            self.client_phase;
        try testing.expectEqual(Phase.connected, phase);
        if (data.len == 0) return;
        if (direction == .client_to_server) {
            self.server_key_update_burst = 0;
        } else {
            // The client resets both post-handshake budgets on non-empty
            // server application data (provideApplicationData).
            self.client_key_update_burst = 0;
            self.ticket_burst = 0;
        }
    }

    fn keyUpdate(self: *Oracle, direction: Direction) !void {
        if (direction == .client_to_server) {
            try testing.expect(
                self.server_key_update_burst < handshake.max_post_handshake_key_updates,
            );
            self.server_key_update_burst += 1;
        } else {
            try testing.expect(
                self.client_key_update_burst < handshake.max_post_handshake_key_updates,
            );
            self.client_key_update_burst += 1;
        }
    }

    fn ticket(self: *Oracle) !void {
        try testing.expect(
            self.ticket_burst < handshake.max_post_handshake_new_session_tickets,
        );
        self.ticket_burst += 1;
    }

    fn check(self: *Oracle, harness: *const Harness) !void {
        try self.checkStates(harness);
        try self.checkPending(harness);
        try self.checkEarly(harness);
        try self.checkBudgets(harness);
        try self.checkTranscripts(harness);
        try self.checkLayers(harness);
    }

    fn checkStates(self: *const Oracle, harness: *const Harness) !void {
        try testing.expectEqual(self.client_phase == .connected, harness.client.isConnected());
        try testing.expectEqual(self.server_phase == .connected, harness.server.isConnected());
        if (self.client_phase == .pre_handshake)
            try testing.expectEqual(ClientHandshake.State.start, harness.client.state());
        if (self.client_phase == .hrr_pending)
            try testing.expectEqual(
                ClientHandshake.State.wait_sh,
                harness.client.state(),
            );
        if (self.server_phase == .pre_handshake or self.server_phase == .hrr_pending)
            try testing.expectEqual(
                ServerHandshake.State.wait_ch,
                harness.server.state(),
            );
        if (self.server_phase == .wait_client_flight)
            try testing.expectEqual(
                ServerHandshake.State.wait_client_finished,
                harness.server.state(),
            );
    }

    fn checkPending(self: *const Oracle, harness: *const Harness) !void {
        try testing.expectEqual(self.client_pending, harness.client.pending_write);
        try testing.expectEqual(self.server_pending, harness.server.pending_write);
    }

    fn checkEarly(self: *const Oracle, harness: *const Harness) !void {
        switch (self.early) {
            .not_offered, .offered => {},
            .declined => try testing.expect(harness.server.early_rx == null),
            .accepted => |params| {
                const selected =
                    harness.server.core.selectedPsk() orelse return error.MissingEarlyPsk;
                try testing.expectEqual(params.suite, selected.cipher_suite);
                try testing.expectEqual(
                    params.identity_index,
                    harness.server.core.selectedPskIndex().?,
                );
                try testing.expectEqualStrings(params.alpn, selected.alpn.?);
                if (harness.server.early_rx != null) {
                    try testing.expectEqual(
                        @as(?u32, params.limit),
                        harness.server.core.earlyDataLimit(),
                    );
                    try testing.expect(harness.server.core.earlyDataReceived() <= params.limit);
                }
            },
        }
        if (self.client_phase == .hrr_pending)
            try testing.expect(harness.client.early_tx == null);
        if (self.client_phase == .connected) {
            try testing.expect(harness.client.early_tx == null);
            try testing.expectEqual(
                self.early == .accepted,
                harness.client.core.earlyDataAccepted(),
            );
        }
        if (self.server_phase == .connected and self.early == .accepted) {
            try testing.expect(harness.server.early_rx == null);
            try testing.expect(harness.server.core.endOfEarlyDataReceived());
        }
    }

    fn checkBudgets(self: *const Oracle, harness: *const Harness) !void {
        if (harness.client.state() == .connected) {
            const connected = harness.client.core.phase.connected;
            try testing.expectEqual(self.client_key_update_burst, connected.key_update_count);
            try testing.expectEqual(
                self.ticket_burst,
                connected.new_session_ticket_count,
            );
        }
        if (harness.server.state() == .connected)
            try testing.expectEqual(
                self.server_key_update_burst,
                harness.server.post_handshake_count,
            );
        if (harness.server.core.client_auth.policy == .required and harness.server.isConnected())
            try testing.expect(harness.server.clientCertificateDer() != null);
    }

    fn checkTranscripts(self: *const Oracle, harness: *const Harness) !void {
        const client_want = self.client_transcript.hash.peek();
        const server_want = self.server_transcript.hash.peek();
        const client_got = try engineTranscript(&harness.client.core.suite);
        const server_got = try engineTranscript(&harness.server.core.suite);
        try testing.expectEqualSlices(u8, &client_want, &client_got);
        try testing.expectEqualSlices(u8, &server_want, &server_got);
    }

    fn checkLayers(self: *Oracle, harness: *const Harness) !void {
        if (harness.client.state() != .start and harness.client.state() != .wait_sh) {
            try checkLayer(&self.client_rx, &harness.client.rx);
            try checkLayer(&self.client_tx, &harness.client.tx);
        }
        if (harness.server.state() != .wait_ch) {
            try checkLayer(&self.server_rx, &harness.server.rx);
            try checkLayer(&self.server_tx, &harness.server.tx);
        }
    }

    fn expectComplete(self: *const Oracle, harness: *const Harness) !void {
        if (self.scenario == .noop) return;
        if (!harness.client.isConnected() or !harness.server.isConnected()) {
            print("incomplete stateful corpus: scenario={s} client={s} server={s}\n", .{
                @tagName(self.scenario),
                @tagName(harness.client.state()),
                @tagName(harness.server.state()),
            });
        }
        try testing.expect(harness.client.isConnected());
        try testing.expect(harness.server.isConnected());
        try testing.expect(harness.client.early_tx == null);
        switch (self.scenario) {
            .hrr, .early_hrr => try testing.expectEqual(Retry.completed, self.retry),
            .early_accept => try testing.expect(harness.server.core.endOfEarlyDataReceived()),
            .early_reject => {
                try testing.expect(!harness.client.core.earlyDataAccepted());
                try testing.expect(self.rejections > 0);
            },
            .client_auth => try testing.expect(harness.server.clientCertificateDer() != null),
            .default_pq => {
                if (tls.capabilities.supportsHybridGroup(.client, .x25519_mlkem768)) {
                    try testing.expectEqual(
                        NamedGroup.x25519_mlkem768,
                        harness.client.negotiatedGroup().?,
                    );
                }
            },
            .error_retry => try testing.expect(self.rejections > 0),
            .post_handshake => {
                try testing.expectEqual(Flood.exhausted, self.key_update_flood);
                try testing.expectEqual(@as(u8, 4), self.ticket_burst);
            },
            else => {},
        }
    }
};

fn engineTranscript(suite: *const Suite) ![Sha256.digest_length]u8 {
    return switch (suite.*) {
        .buffering => |*buffering| buffering.sha256.peek(),
        .sha256 => |*arm| arm.transcript.peek(),
        .sha384 => error.UnexpectedTranscriptSuite,
    };
}

fn checkLayer(model: *LayerModel, layer: anytype) !void {
    if (model.* == .absent) {
        model.* = .{ .present = .{ .iv = layer.iv.data, .sequence = layer.seq, .epoch = 0 } };
        return;
    }
    const current = &model.present;
    if (!mem.eql(u8, &current.iv, &layer.iv.data)) {
        try testing.expectEqual(@as(u64, 0), layer.seq);
        current.iv = layer.iv.data;
        current.sequence = 0;
        current.epoch += 1;
        return;
    }
    try testing.expect(layer.seq == current.sequence or layer.seq == current.sequence + 1);
    current.sequence = layer.seq;
}

const Snapshot = struct {
    client_state: ClientHandshake.State,
    server_state: ServerHandshake.State,
    client_core_state: tls.handshake_core.Client.State,
    server_core_state: tls.handshake_core.Server.State,
    client_rx_sequence: ?u64,
    client_tx_sequence: ?u64,
    server_rx_sequence: ?u64,
    server_tx_sequence: ?u64,
    early_tx_sequence: ?u64,
    early_rx_sequence: ?u64,
    client_pending: PendingWrite,
    server_pending: PendingWrite,
    client_key_update: handshake.KeyUpdateObligation,
    server_key_update: handshake.KeyUpdateObligation,
    early_skip: u32,
    early_received: u32,

    fn init(harness: *const Harness) Snapshot {
        const client_layers =
            harness.client.state() != .start and harness.client.state() != .wait_sh;
        const server_layers = harness.server.state() != .wait_ch;
        return .{
            .client_state = harness.client.state(),
            .server_state = harness.server.state(),
            .client_core_state = harness.client.core.state(),
            .server_core_state = harness.server.core.state(),
            .client_rx_sequence = if (client_layers) harness.client.rx.seq else null,
            .client_tx_sequence = if (client_layers) harness.client.tx.seq else null,
            .server_rx_sequence = if (server_layers) harness.server.rx.seq else null,
            .server_tx_sequence = if (server_layers) harness.server.tx.seq else null,
            .early_tx_sequence = if (harness.client.early_tx) |early| early.seq else null,
            .early_rx_sequence = if (harness.server.early_rx) |early| early.seq else null,
            .client_pending = harness.client.pending_write,
            .server_pending = harness.server.pending_write,
            .client_key_update = harness.client.key_update_obligation,
            .server_key_update = harness.server.key_update_obligation,
            .early_skip = harness.server.core.earlyDataSkipBytes(),
            .early_received = harness.server.core.earlyDataReceived(),
        };
    }

    fn checkClient(self: *const Snapshot, harness: *const Harness) !void {
        const layers: Presence = if (harness.client.state() != .start and
            harness.client.state() != .wait_sh) .present else .absent;
        const early_sequence =
            if (harness.client.early_tx) |early| early.seq else null;
        if (self.client_state != harness.client.state() or
            self.client_core_state != harness.client.core.state() or
            self.client_rx_sequence != sequenceIf(layers, &harness.client.rx) or
            self.client_tx_sequence != sequenceIf(layers, &harness.client.tx) or
            self.early_tx_sequence != early_sequence)
        {
            print("stateful invariant: client error rollback violated\n", .{});
            return error.ClientRollbackViolated;
        }
        try testing.expectEqual(self.client_pending, harness.client.pending_write);
        try testing.expectEqual(self.client_key_update, harness.client.key_update_obligation);
    }

    fn checkServer(self: *const Snapshot, harness: *const Harness) !void {
        const layers: Presence =
            if (harness.server.state() != .wait_ch) .present else .absent;
        const early_sequence =
            if (harness.server.early_rx) |early| early.seq else null;
        if (self.server_state != harness.server.state() or
            self.server_core_state != harness.server.core.state() or
            self.server_rx_sequence != sequenceIf(layers, &harness.server.rx) or
            self.server_tx_sequence != sequenceIf(layers, &harness.server.tx) or
            self.early_rx_sequence != early_sequence)
        {
            print("stateful invariant: server error rollback violated\n", .{});
            return error.ServerRollbackViolated;
        }
        try testing.expectEqual(self.server_pending, harness.server.pending_write);
        try testing.expectEqual(self.server_key_update, harness.server.key_update_obligation);
        try testing.expectEqual(self.early_skip, harness.server.core.earlyDataSkipBytes());
        try testing.expectEqual(
            self.early_received,
            harness.server.core.earlyDataReceived(),
        );
    }
};

fn sequenceIf(presence: Presence, layer: anytype) ?u64 {
    return if (presence == .present) layer.seq else null;
}

const Wire = struct {
    bytes: [max_flight_len]u8,
    len: u32,
    position: u32,
    kind: RecordKind,
    delivery: Delivery,

    const Delivery = enum { untouched, streaming };

    fn init() Wire {
        return .{
            .bytes = undefined,
            .len = 0,
            .position = 0,
            .kind = .none,
            .delivery = .untouched,
        };
    }

    fn set(self: *Wire, record: []const u8, kind: RecordKind) !void {
        if (self.len != 0 or self.delivery != .untouched) return error.OutboundFlightAlreadyQueued;
        try testing.expect(record.len <= self.bytes.len);
        @memcpy(self.bytes[0..record.len], record);
        self.len = @intCast(record.len);
        self.position = 0;
        self.kind = kind;
    }

    fn current(self: *const Wire) !?[]const u8 {
        if (self.position == self.len) return null;
        const header = try frame.parseHeader(self.bytes[self.position..self.len]);
        const record_len = frame.header_len + @as(u32, header.length());
        if (record_len > self.len - self.position) return error.InvalidQueuedRecord;
        return self.bytes[self.position..][0..record_len];
    }

    fn consume(self: *Wire) !void {
        const record = (try self.current()) orelse return;
        self.position += @intCast(record.len);
        if (self.position == self.len) self.* = .init();
    }
};

const Plaintext = struct {
    bytes: [frame.max_plaintext_len]u8,
    len: u32,

    fn init() Plaintext {
        return .{ .bytes = undefined, .len = 0 };
    }

    fn slice(self: *const Plaintext) []const u8 {
        return self.bytes[0..self.len];
    }

    fn set(self: *Plaintext, bytes: []const u8) !void {
        try testing.expect(bytes.len <= self.bytes.len);
        @memcpy(self.bytes[0..bytes.len], bytes);
        self.len = @intCast(bytes.len);
    }
};

const SavedRecord = struct {
    bytes: [max_wire_len]u8,
    len: u32,
    kind: RecordKind,
    presence: Presence,

    fn init() SavedRecord {
        return .{ .bytes = undefined, .len = 0, .kind = .none, .presence = .absent };
    }

    fn set(self: *SavedRecord, record: []const u8, kind: RecordKind) void {
        assert(record.len <= self.bytes.len);
        @memcpy(self.bytes[0..record.len], record);
        self.len = @intCast(record.len);
        self.kind = kind;
        self.presence = .present;
    }
};

const TicketLookup = struct {
    ticket: *const SessionTicket,
    suite: CipherSuite,
    alpn: ?[]const u8,

    fn lookup(
        context: *anyopaque,
        query: *const PskQuery,
        out: *PskEntry,
    ) bool {
        const self: *TicketLookup = @ptrCast(@alignCast(context));
        if (!mem.eql(u8, query.identity, self.ticket.identity.constSlice())) return false;
        out.* = .init(self.ticket.psk.constSlice(), self.suite);
        out.max_early_data_size = self.ticket.max_early_data_size;
        out.alpn = self.alpn;
        return true;
    }
};

const Harness = struct {
    client: ClientHandshake,
    server: ServerHandshake,
    oracle: Oracle,
    server_signer: signature.PrivateKey,
    client_signer: signature.PrivateKey,
    ticket: SessionTicket,
    lookup: TicketLookup,
    groups: [1]NamedGroup,
    client_wire: Wire,
    server_wire: Wire,
    client_plaintext: Plaintext,
    server_plaintext: Plaintext,
    client_plaintext_split: u32,
    last_client: SavedRecord,
    last_server: SavedRecord,
    client_out: [max_wire_len]u8,
    server_out: [max_wire_len]u8,
    client_reassembly: [ClientHandshake.recommended_handshake_storage]u8,
    server_reassembly: [ServerHandshake.ch_reassembly_buffer_size]u8,
    client_leaf_key: [ClientHandshake.leaf_key_storage_len]u8 = undefined,
    server_leaf_key: [ServerHandshake.leaf_key_storage_len]u8 = undefined,
    client_certificate: [1024]u8,

    fn init(self: *Harness, scenario: Scenario) !void {
        self.groups = .{hrrGroup()};
        self.client_wire = .init();
        self.server_wire = .init();
        self.client_plaintext = .init();
        self.server_plaintext = .init();
        self.client_plaintext_split = 0;
        self.last_client = .init();
        self.last_server = .init();
        self.oracle = .init(scenario);
        self.server_signer = try .fromP256Scalar(fixtures.server_ecdsa_scalar[0..32]);
        errdefer self.server_signer.deinit();
        try self.initTicket(scenario);
        self.client_signer = try .fromP256Scalar(fixtures.client_ecdsa_scalar[0..32]);
        errdefer self.client_signer.deinit();
        self.client = .init(try self.clientConfig(scenario));
        errdefer self.client.deinit();
        self.server = .init(try self.serverConfig(scenario), .{
            .keypairs = try deterministicKeyPairs(0x52),
            .random = .zero,
            .reassembly = &self.server_reassembly,
            .leaf_key_storage = &self.server_leaf_key,
            .client_cert_buffer = &self.client_certificate,
        });
    }

    fn deinit(self: *Harness) void {
        self.server.deinit();
        self.client.deinit();
        self.client_signer.deinit();
        self.server_signer.deinit();
        self.ticket.secureZero();
        self.* = undefined;
    }

    fn initTicket(self: *Harness, scenario: Scenario) !void {
        if (scenario.offersEarlyData())
            try self.establishTicket()
        else {
            self.ticket = .init(0, 3600, .aes_128_gcm_sha256, null);
            self.ticket.identity.appendSliceAssumeCapacity("stateful-ticket");
            self.ticket.psk.appendSliceAssumeCapacity(&@as([32]u8, @splat(0x42)));
        }
        self.lookup = .{
            .ticket = &self.ticket,
            .suite = .aes_128_gcm_sha256,
            .alpn = if (scenario == .early_reject) mismatched_ticket_alpn else ticket_alpn,
        };
    }

    fn establishTicket(self: *Harness) !void {
        var client_leaf_key: [ClientHandshake.leaf_key_storage_len]u8 = undefined;
        var server_leaf_key: [ServerHandshake.leaf_key_storage_len]u8 = undefined;
        var client: ClientHandshake = .init(.{
            .keypairs = try deterministicKeyPairs(0x61),
            .host_name = null,
            .now_sec = 0,
            .random = .zero,
            .insecure_no_chain_anchor = true,
            .alpn_protocols = &.{ticket_alpn},
            .leaf_key_storage = &client_leaf_key,
        });
        defer client.deinit();
        var server: ServerHandshake = .init(.{
            .alpn_protocols = &.{ticket_alpn},
            .credentials = .{ .single = try .init(
                .init(&.{&fixtures.server_ecdsa_cert_der}),
                self.server_signer.signer(),
            ) },
        }, .{
            .keypairs = try deterministicKeyPairs(0x71),
            .random = .zero,
            .leaf_key_storage = &server_leaf_key,
        });
        defer server.deinit();
        var client_out: [max_wire_len]u8 = undefined;
        var server_out: [max_wire_len]u8 = undefined;
        const hello = try client.start(&client_out);
        client.completeWrite();
        const server_hello = try server.acceptClientHello(hello, &server_out);
        try client.processServerHello(server_hello[frame.header_len..]);
        const flight = (try server.sendServerFlight(&server_out)).?;
        server.completeWrite();
        const finished = switch (try client.handleRecord(@constCast(flight), &client_out)) {
            .write => |record| record,
            else => return error.MissingClientFinished,
        };
        client.completeWrite();
        try server.processClientFinished(client_out[0..finished.len]);
        var prepared = try server.deriveTicketPsk();
        defer prepared.secureZero();
        const ticket_record = try server.sendNewSessionTicket(&prepared, .{
            .ticket_lifetime = 3600,
            .ticket_age_add = 0x12345678,
            .ticket = "stateful-ticket",
        }, &server_out);
        server.completeWrite();
        const ticket_event = try client.handleRecord(@constCast(ticket_record), &client_out);
        const nst = switch (ticket_event) {
            .new_session_ticket => |ticket| ticket,
            else => return error.MissingSessionTicket,
        };
        var established = try client.deriveSessionTicket(nst);
        defer established.secureZero();
        self.ticket = .init(
            established.ticket_age_add,
            established.ticket_lifetime,
            established.cipher_suite,
            1024,
        );
        self.ticket.identity.appendSliceAssumeCapacity(established.identity.constSlice());
        self.ticket.psk.appendSliceAssumeCapacity(established.psk.constSlice());
        self.ticket.alpn_protocol.appendSliceAssumeCapacity(established.alpn_protocol.constSlice());
        // The engine's ticket encoder omits early_data, so this target attaches
        // its test policy to real resumption material rather than a fake PSK.
    }

    fn clientConfig(self: *Harness, scenario: Scenario) !ClientHandshake.Config {
        const client_auth = scenario == .client_auth;
        return .{
            .keypairs = try deterministicKeyPairs(0x43),
            .host_name = null,
            .now_sec = 0,
            .random = .zero,
            .insecure_no_chain_anchor = true,
            .alpn_protocols = if (scenario.offersEarlyData()) &.{ticket_alpn} else &.{},
            .hybrid = if (scenario.needsHrr())
                .{ .supported_groups = &self.groups, .initial_key_share = null }
            else if (scenario == .default_pq)
                .recommended
            else
                .empty,
            .reassembly = &self.client_reassembly,
            .leaf_key_storage = &self.client_leaf_key,
            .credentials = if (client_auth)
                try .init(
                    .init(&.{&fixtures.client_ecdsa_cert_der}),
                    self.client_signer.signer(),
                )
            else
                null,
        };
    }

    fn serverConfig(
        self: *Harness,
        scenario: Scenario,
    ) ServerHandshake.CredentialError!ServerHandshake.ServerConfig {
        return .{
            .alpn_protocols = if (scenario.offersEarlyData()) &.{ticket_alpn} else &.{},
            .credentials = .{ .single = try .init(
                .init(&.{&fixtures.server_ecdsa_cert_der}),
                self.server_signer.signer(),
            ) },
            .client_auth = if (scenario == .client_auth) .required else .none,
            .insecure_no_client_chain_anchor = true,
            .psk_lookup = if (scenario == .early_accept or scenario == .early_reject)
                .{ .context = &self.lookup, .lookup = TicketLookup.lookup }
            else
                null,
            .hybrid_groups = if (scenario.needsHrr())
                &self.groups
            else if (scenario == .default_pq)
                tls.capabilities.recommended_server_groups
            else
                &.{},
            .early_data_skip_limit = if (scenario == .early_reject)
                early_skip_limit
            else
                frame.max_ciphertext_len,
        };
    }

    fn wire(self: *Harness, direction: Direction) *Wire {
        return if (direction == .client_to_server)
            &self.client_wire
        else
            &self.server_wire;
    }

    fn plaintext(self: *Harness, direction: Direction) *Plaintext {
        return if (direction == .client_to_server)
            &self.client_plaintext
        else
            &self.server_plaintext;
    }
};

fn deterministicKeyPairs(seed: u8) !KeyPairs {
    return .initWithP256(
        try .generateDeterministic(.init(@splat(seed))),
        try .generateDeterministic(.init(@splat(seed + 1))),
    );
}

fn hrrGroup() NamedGroup {
    if (tls.capabilities.supportsHybridGroup(.client, .x25519_mlkem768))
        return .x25519_mlkem768;
    return .secp256r1_mlkem768;
}

fn scenarioSupported(scenario: Scenario) bool {
    if (!scenario.needsHrr()) return true;
    return tls.capabilities.supportsHybridGroup(.client, hrrGroup()) and
        tls.capabilities.supportsHybridGroup(.server, hrrGroup());
}

const Call = union(enum) {
    rejected,
    accepted: Event,
};

fn callReceiver(
    harness: *Harness,
    direction: Direction,
    record: []u8,
    output: OutputMode,
) !Call {
    const before: Snapshot = .init(harness);
    const event = if (direction == .client_to_server)
        harness.server.handleRecord(record, &harness.server_out)
    else if (output == .empty)
        harness.client.handleRecord(record, &.{})
    else
        harness.client.handleRecord(record, &harness.client_out);
    const accepted = event catch {
        if (direction == .client_to_server)
            try before.checkServer(harness)
        else
            try before.checkClient(harness);
        harness.oracle.rejections +|= 1;
        return .rejected;
    };
    return .{ .accepted = accepted };
}

fn acknowledge(harness: *Harness, direction: Direction) !void {
    const wire = harness.wire(direction);
    if (wire.delivery == .untouched) {
        if (direction == .client_to_server) {
            try testing.expectEqual(
                PendingWrite.pending,
                harness.client.pending_write,
            );
            harness.client.completeWrite();
            harness.oracle.client_pending = .idle;
        } else {
            try testing.expectEqual(
                PendingWrite.pending,
                harness.server.pending_write,
            );
            harness.server.completeWrite();
            harness.oracle.server_pending = .idle;
        }
    }
    wire.delivery = .streaming;
}

fn startClient(harness: *Harness) !void {
    if (harness.client.state() != .start or harness.client_wire.len != 0) return;
    const before: Snapshot = .init(harness);
    const record = if (harness.oracle.scenario.offersEarlyData())
        harness.client.startWithPsk(&harness.client_out, .{ .resumption = .{
            .ticket = &harness.ticket,
            .age_ms = 0,
            .early_data = .offer,
        } })
    else
        harness.client.start(&harness.client_out);
    const hello = record catch |err| {
        try before.checkClient(harness);
        return err;
    };
    try harness.client_wire.set(hello, .client_hello);
    try harness.client_plaintext.set(hello[frame.header_len..]);
    if (harness.oracle.scenario == .default_pq)
        try assertDefaultHybridShape(harness.client_plaintext.slice());
    try harness.oracle.clientStarted(harness.client_plaintext.slice());
}

/// #248 — the shipped policy's first flight leads both lists with the hybrid
/// group and carries the 1,216-byte X25519MLKEM768 share. A mutation that
/// reorders the lists or resizes the share fails here, in the fuzz path.
fn assertDefaultHybridShape(msg: []const u8) !void {
    if (!tls.capabilities.supportsHybridGroup(.client, .x25519_mlkem768)) return;

    const groups = findClientExtension(msg, 0x000a) orelse return error.MissingExtension;
    try testing.expect(groups.len >= 4);
    const group_list = groups[2..];
    try testing.expectEqual(
        @backingInt(NamedGroup.x25519_mlkem768),
        mem.readInt(u16, group_list[0..2], .big),
    );

    const shares = findClientExtension(msg, 0x0033) orelse return error.MissingExtension;
    try testing.expect(shares.len >= 6);
    const entry = shares[2..];
    try testing.expectEqual(
        @backingInt(NamedGroup.x25519_mlkem768),
        mem.readInt(u16, entry[0..2], .big),
    );
    try testing.expectEqual(@as(u16, 1216), mem.readInt(u16, entry[2..4], .big));
}

/// Walk a ClientHello to one extension body. Test-only: the engine parses with
/// client_hello, which keeps group order in the wire bytes rather than a set.
fn findClientExtension(msg: []const u8, wanted: u16) ?[]const u8 {
    if (msg.len < 4 + 2 + 32 + 1) return null;
    var i: usize = 4 + 2 + 32;
    const session_id_len = msg[i];
    i += 1 + session_id_len;
    if (i + 2 > msg.len) return null;
    i += 2 + mem.readInt(u16, msg[i..][0..2], .big);
    if (i + 1 > msg.len) return null;
    i += 1 + msg[i];
    if (i + 2 > msg.len) return null;
    i += 2;
    const end = i + mem.readInt(u16, msg[i - 2 ..][0..2], .big);
    while (i + 4 <= end and i + 4 <= msg.len) {
        const extension_type = mem.readInt(u16, msg[i..][0..2], .big);
        const len = mem.readInt(u16, msg[i + 2 ..][0..2], .big);
        i += 4;
        if (i + len > msg.len) return null;
        if (extension_type == wanted) return msg[i..][0..len];
        i += len;
    }
    return null;
}

fn sendServerFlight(harness: *Harness) !void {
    if (!harness.server.needsServerFlight() or harness.server_wire.len != 0) return;
    const before: Snapshot = .init(harness);
    const result = harness.server.sendServerFlight(&harness.server_out) catch |err| {
        try before.checkServer(harness);
        return err;
    };
    const record = result orelse return error.MissingServerFlight;
    try harness.server_wire.set(record, .server_flight);
    try captureServerFlight(harness);
    try harness.oracle.absorbMessages(.server, harness.server_plaintext.slice());
    harness.oracle.server_pending = .pending;
}

fn captureServerFlight(harness: *Harness) !void {
    var peer = try peer_layer.fromClientRx(&harness.client);
    defer peer.deinit();
    const record = (try harness.server_wire.current()).?;
    try decryptInto(&peer, record, &harness.server_plaintext);
}

fn decryptInto(peer: *RecordLayer, record: []const u8, plaintext: *Plaintext) !void {
    var mutable: [max_wire_len]u8 = undefined;
    @memcpy(mutable[0..record.len], record);
    const decrypted = try peer.decrypt(mutable[0..record.len]);
    try plaintext.set(decrypted.content);
}

fn captureClientFlight(harness: *Harness) !void {
    harness.client_plaintext.len = 0;
    harness.client_plaintext_split = 0;
    var position: u32 = 0;
    while (position < harness.client_wire.len) {
        const header = try frame.parseHeader(
            harness.client_wire.bytes[position..harness.client_wire.len],
        );
        const record_len = frame.header_len + @as(u32, header.length());
        const record = harness.client_wire.bytes[position..][0..record_len];
        const early = harness.server.early_rx != null and position == 0 and
            harness.oracle.early == .accepted;
        if (early) {
            var peer = try peer_layer.fromServerEarlyRx(&harness.server);
            defer peer.deinit();
            try appendDecrypted(&peer, record, &harness.client_plaintext);
            harness.client_plaintext_split = harness.client_plaintext.len;
        } else {
            var peer = try peer_layer.fromServerRx(&harness.server);
            defer peer.deinit();
            try appendDecrypted(&peer, record, &harness.client_plaintext);
        }
        position += record_len;
    }
}

fn appendDecrypted(peer: *RecordLayer, record: []const u8, plaintext: *Plaintext) !void {
    var decoded: Plaintext = .init();
    try decryptInto(peer, record, &decoded);
    const old_len = plaintext.len;
    try testing.expect(old_len + decoded.len <= plaintext.bytes.len);
    @memcpy(plaintext.bytes[old_len..][0..decoded.len], decoded.slice());
    plaintext.len += decoded.len;
}

fn helloKind(record: []const u8) !HelloKind {
    const header = try frame.parseHeader(record);
    const message = record[frame.header_len..][0..header.length()];
    if (message.len < 6 + 32) return .final;
    const retry = mem.eql(
        u8,
        message[6..][0..32],
        &tls.server_hello.hello_retry_request_random,
    );
    return if (retry) .retry else .final;
}

fn installServerHello(harness: *Harness, record: []const u8) !void {
    try harness.server_wire.set(record, .server_hello);
    const header = try frame.parseHeader(record);
    try harness.server_plaintext.set(record[frame.header_len..][0..header.length()]);
    try harness.oracle.serverHello(
        .server,
        harness.server_plaintext.slice(),
        try helloKind(record),
    );
    harness.oracle.server_pending = .pending;
}

fn installClientHello2(harness: *Harness, record: []const u8) !void {
    try harness.client_wire.set(record, .client_hello);
    const header = try frame.parseHeader(record);
    try harness.client_plaintext.set(record[frame.header_len..][0..header.length()]);
    harness.oracle.absorb(.client, harness.client_plaintext.slice());
    harness.oracle.client_pending = .pending;
}

fn installClientFlight(harness: *Harness, record: []const u8) !void {
    try harness.client_wire.set(record, .client_flight);
    try captureClientFlight(harness);
    try harness.oracle.absorbMessages(.client, harness.client_plaintext.slice());
    harness.oracle.client_phase = .connected;
    harness.oracle.client_pending = .pending;
}

fn processEvent(harness: *Harness, direction: Direction, kind: RecordKind, event: Event) !void {
    switch (event) {
        .write => |record| switch (kind) {
            .client_hello => try installServerHello(harness, record),
            .server_hello => try installClientHello2(harness, record),
            .server_flight => try installClientFlight(harness, record),
            else => return error.UnexpectedWriteEvent,
        },
        .application_data => |data| try harness.oracle.application(direction, kind, data),
        .key_update => |update| {
            try harness.oracle.keyUpdate(direction);
            if (update.response) |response| {
                const opposite = direction.opposite();
                try harness.wire(opposite).set(response, .key_update);
                if (opposite == .client_to_server)
                    harness.oracle.client_pending = .pending
                else
                    harness.oracle.server_pending = .pending;
            }
        },
        .new_session_ticket => try harness.oracle.ticket(),
        // RFC 8446 §6.1 — close_notify ends one direction, and the engine does
        // not latch it: the caller ignores what follows. Both engines stay
        // connected, so data after close_notify still arrives.
        .closed => try testing.expectEqual(RecordKind.alert, kind),
        .none => {},
    }
}

fn saveLast(
    harness: *Harness,
    direction: Direction,
    record: []const u8,
    kind: RecordKind,
) void {
    if (direction == .client_to_server)
        harness.last_client.set(record, kind)
    else
        harness.last_server.set(record, kind);
}

fn deliverWhole(
    harness: *Harness,
    direction: Direction,
    mode: OutputMode,
    fault: DeliveryFault,
) !void {
    const wire = harness.wire(direction);
    const queued = (try wire.current()) orelse return;
    if (harness.wire(direction.opposite()).len != 0) return;
    var record_buffer: [max_wire_len]u8 = undefined;
    @memcpy(record_buffer[0..queued.len], queued);
    const record_len = queued.len - @intFromBool(fault == .malformed);
    const kind = wire.kind;
    try acknowledge(harness, direction);
    const call = try callReceiver(harness, direction, record_buffer[0..record_len], mode);
    switch (call) {
        .rejected => {
            if (fault == .malformed or mode == .empty) return;
            try wire.consume();
        },
        .accepted => |event| {
            if (fault == .malformed) return error.MalformedRecordAccepted;
            try acceptPlaintext(harness, kind);
            try processEvent(harness, direction, kind, event);
            saveLast(harness, direction, queued, kind);
            try wire.consume();
        },
    }
}

fn acceptPlaintext(harness: *Harness, kind: RecordKind) !void {
    switch (kind) {
        .client_hello => {
            try harness.oracle.absorbServerClientHello(harness.client_plaintext.slice());
        },
        .server_hello => try harness.oracle.serverHello(
            .client,
            harness.server_plaintext.slice(),
            try helloKind((try harness.server_wire.current()).?),
        ),
        .server_flight => try harness.oracle.absorbMessages(
            .client,
            harness.server_plaintext.slice(),
        ),
        .client_flight => {
            const split = harness.client_plaintext_split;
            const offset = if (harness.client_wire.position == 0) @as(u32, 0) else split;
            const end = if (offset == 0 and split != 0) split else harness.client_plaintext.len;
            try harness.oracle.absorbMessages(
                .server,
                harness.client_plaintext.slice()[offset..end],
            );
            if (harness.server.isConnected()) harness.oracle.server_phase = .connected;
        },
        else => {},
    }
}

fn deliverFragment(harness: *Harness, direction: Direction, order: Order) !void {
    const wire = harness.wire(direction);
    if ((try wire.current()) == null) return;
    if (wire.kind == .client_hello and direction == .client_to_server and order == .in_order)
        return fragmentClientHello(harness);
    if ((wire.kind == .server_flight or wire.kind == .client_flight) and
        harness.client_plaintext_split == 0)
        return fragmentProtected(harness, direction, order);
}

fn fragmentClientHello(harness: *Harness) !void {
    const plaintext = harness.client_plaintext.slice();
    if (plaintext.len < 8 or harness.server_wire.len != 0) return;
    const split: u32 = @intCast(plaintext.len / 2);
    var first: [max_wire_len]u8 = undefined;
    var second: [max_wire_len]u8 = undefined;
    const first_record = try plaintextRecord(&first, plaintext[0..split]);
    const second_record = try plaintextRecord(&second, plaintext[split..]);
    try acknowledge(harness, .client_to_server);
    const first_call = try callReceiver(
        harness,
        .client_to_server,
        first_record,
        .normal,
    );
    if (first_call == .rejected) return harness.oracle.check(harness);
    try testing.expect(first_call.accepted == .none);
    try harness.oracle.check(harness);
    const second_call = try callReceiver(
        harness,
        .client_to_server,
        second_record,
        .normal,
    );
    if (second_call == .rejected) return harness.oracle.check(harness);
    try harness.oracle.absorbServerClientHello(plaintext);
    try processEvent(harness, .client_to_server, .client_hello, second_call.accepted);
    saveLast(
        harness,
        .client_to_server,
        (try harness.client_wire.current()).?,
        .client_hello,
    );
    try harness.client_wire.consume();
}

fn plaintextRecord(out: []u8, message: []const u8) ![]u8 {
    const header: frame.Header = .init(.handshake, @intCast(message.len));
    header.write(out[0..frame.header_len]);
    @memcpy(out[frame.header_len..][0..message.len], message);
    return out[0 .. frame.header_len + message.len];
}

fn fragmentProtected(harness: *Harness, direction: Direction, order: Order) !void {
    const source = harness.plaintext(direction).slice();
    if (source.len < 2 or harness.wire(direction.opposite()).len != 0) return;
    const split: u32 = @intCast(source.len / 2);
    var peer = if (direction == .client_to_server)
        try peer_layer.fromServerRx(&harness.server)
    else
        try peer_layer.fromClientRx(&harness.client);
    defer peer.deinit();
    var first: [max_wire_len]u8 = undefined;
    var second: [max_wire_len]u8 = undefined;
    const first_record = try peer.encrypt(.handshake, source[0..split], &first);
    const second_record = try peer.encrypt(.handshake, source[split..], &second);
    try acknowledge(harness, direction);
    if (order == .reordered) {
        // Failed deprotection clears its input, so the retry needs pristine bytes.
        var retry: [max_wire_len]u8 = undefined;
        @memcpy(retry[0..second_record.len], second_record);
        const reordered = try callReceiver(
            harness,
            direction,
            retry[0..second_record.len],
            .normal,
        );
        if (reordered != .rejected) return error.OutOfOrderFragmentAccepted;
        try harness.oracle.check(harness);
    }
    try deliverProtectedFragments(harness, direction, first_record, second_record, split);
}

fn deliverProtectedFragments(
    harness: *Harness,
    direction: Direction,
    first: []u8,
    second: []u8,
    split: u32,
) !void {
    const kind = harness.wire(direction).kind;
    const role: Role = if (direction == .client_to_server) .server else .client;
    const source = harness.plaintext(direction).slice();
    var absorbed: u32 = 0;
    const first_call = try callReceiver(harness, direction, first, .normal);
    if (first_call == .rejected) return harness.oracle.check(harness);
    try harness.oracle.absorbPrefix(role, source, split, &absorbed);
    try harness.oracle.check(harness);
    const second_call = try callReceiver(harness, direction, second, .normal);
    if (second_call == .rejected) return harness.oracle.check(harness);
    try harness.oracle.absorbPrefix(role, source, @intCast(source.len), &absorbed);
    try testing.expectEqual(@as(u32, @intCast(source.len)), absorbed);
    if (kind == .client_flight and harness.server.isConnected())
        harness.oracle.server_phase = .connected;
    try processEvent(harness, direction, kind, second_call.accepted);
    saveLast(harness, direction, (try harness.wire(direction).current()).?, kind);
    try harness.wire(direction).consume();
}

fn sendEarlyData(harness: *Harness) !void {
    if (harness.client.early_tx == null or harness.client_wire.len != 0 or
        harness.client.pending_write == .pending) return;
    const before: Snapshot = .init(harness);
    const record = harness.client.sendEarlyData(
        early_payload,
        &harness.client_out,
    ) catch |err| {
        try before.checkClient(harness);
        return err;
    };
    try harness.client_wire.set(record, .early_data);
    harness.oracle.client_pending = .pending;
}

fn sendApplication(harness: *Harness, direction: Direction) !void {
    const engine_connected = if (direction == .client_to_server)
        harness.client.isConnected()
    else
        harness.server.isConnected();
    if (!engine_connected or harness.wire(direction).len != 0) return;
    if (direction == .client_to_server and
        harness.client.pending_write == .pending) return;
    if (direction == .server_to_client and
        harness.server.pending_write == .pending) return;
    if (direction == .client_to_server and
        harness.client.key_update_obligation == .response_owed) return;
    if (direction == .server_to_client and
        harness.server.key_update_obligation == .response_owed) return;
    const before: Snapshot = .init(harness);
    const result = if (direction == .client_to_server)
        harness.client.sendApplicationData("client-app", &harness.client_out)
    else
        harness.server.sendApplicationData("server-app", &harness.server_out);
    const record = result catch |err| {
        if (direction == .client_to_server)
            try before.checkClient(harness)
        else
            try before.checkServer(harness);
        return err;
    };
    try harness.wire(direction).set(record, .application_data);
    if (direction == .client_to_server)
        harness.oracle.client_pending = .pending
    else
        harness.oracle.server_pending = .pending;
}

fn sendKeyUpdate(harness: *Harness, direction: Direction, request: KeyUpdateRequest) !void {
    const connected = if (direction == .client_to_server)
        harness.client.isConnected()
    else
        harness.server.isConnected();
    if (!connected or harness.wire(direction).len != 0) return;
    if (direction == .client_to_server and
        harness.client.pending_write == .pending) return;
    if (direction == .server_to_client and
        harness.server.pending_write == .pending) return;
    const before: Snapshot = .init(harness);
    const result = if (direction == .client_to_server)
        harness.client.sendKeyUpdate(&harness.client_out, request)
    else
        harness.server.sendKeyUpdate(&harness.server_out, request);
    const record = result catch |err| {
        if (direction == .client_to_server)
            try before.checkClient(harness)
        else
            try before.checkServer(harness);
        return err;
    };
    try harness.wire(direction).set(record, .key_update);
    if (direction == .client_to_server)
        harness.oracle.client_pending = .pending
    else
        harness.oracle.server_pending = .pending;
}

fn sendTicket(harness: *Harness) !void {
    if (!harness.server.isConnected() or harness.server_wire.len != 0 or
        harness.server.pending_write == .pending) return;
    const derive_before: Snapshot = .init(harness);
    var prepared = harness.server.deriveTicketPsk() catch {
        try derive_before.checkServer(harness);
        return;
    };
    defer prepared.secureZero();
    const before: Snapshot = .init(harness);
    const result = harness.server.sendNewSessionTicket(&prepared, .{
        .ticket_lifetime = 3600,
        .ticket_age_add = 0x12345678,
        .ticket = "stateful-ticket",
    }, &harness.server_out) catch |err| {
        try before.checkServer(harness);
        return err;
    };
    try harness.server_wire.set(result, .new_session_ticket);
    harness.oracle.server_pending = .pending;
}

fn sendClose(harness: *Harness, direction: Direction) !void {
    const connected = if (direction == .client_to_server)
        harness.client.isConnected()
    else
        harness.server.isConnected();
    if (!connected or harness.wire(direction).len != 0) return;
    const before: Snapshot = .init(harness);
    const result = if (direction == .client_to_server)
        harness.client.sendAlert(.close_notify, &harness.client_out)
    else
        harness.server.sendAlert(.close_notify, &harness.server_out);
    const record = result catch |err| {
        if (direction == .client_to_server)
            try before.checkClient(harness)
        else
            try before.checkServer(harness);
        return err;
    };
    try harness.wire(direction).set(record, .alert);
    if (direction == .client_to_server)
        harness.oracle.client_pending = .pending
    else
        harness.oracle.server_pending = .pending;
}

fn keyUpdateFlood(harness: *Harness) !void {
    if (!harness.server.isConnected() or !harness.client.isConnected()) return;
    if (harness.client_wire.len != 0 or harness.server_wire.len != 0) return;
    if (harness.client.pending_write == .pending or
        harness.server.pending_write == .pending) return;
    var count: u8 = 0;
    while (count < handshake.max_post_handshake_key_updates + 1) : (count += 1) {
        try sendKeyUpdate(harness, .server_to_client, .update_not_requested);
        try harness.oracle.check(harness);
        if (harness.server_wire.len == 0) return;
        const rejections = harness.oracle.rejections;
        try deliverWhole(harness, .server_to_client, .normal, .none);
        try harness.oracle.check(harness);
        if (harness.oracle.rejections != rejections) {
            harness.oracle.key_update_flood = .exhausted;
            return;
        }
        if (harness.server_wire.len != 0) return;
    }
    return error.KeyUpdateFloodNotBounded;
}

fn ticketBurst(harness: *Harness) !void {
    var count: u8 = 0;
    while (count < 4) : (count += 1) {
        try sendTicket(harness);
        try harness.oracle.check(harness);
        try deliverWhole(harness, .server_to_client, .normal, .none);
        try harness.oracle.check(harness);
    }
}

fn garbage(harness: *Harness, direction: Direction, input: []const u8) !void {
    if (harness.wire(direction.opposite()).len != 0) return;
    const fallback = [_]u8{ 0x17, 0x03, 0x03, 0x00, 0x02, 0xaa, 0xbb };
    const bytes = if (input.len == 0) &fallback else input;
    var record: [max_garbage_len]u8 = undefined;
    const len = @min(bytes.len, record.len);
    @memcpy(record[0..len], bytes[0..len]);
    const call = try callReceiver(harness, direction, record[0..len], .normal);
    if (call == .accepted) try processEvent(harness, direction, .garbage, call.accepted);
}

fn replay(harness: *Harness, direction: Direction) !void {
    const saved = if (direction == .client_to_server)
        &harness.last_client
    else
        &harness.last_server;
    if (saved.presence == .absent or
        saved.kind == .client_hello or
        saved.kind == .server_hello) return;
    if (harness.wire(direction.opposite()).len != 0) return;
    var record: [max_wire_len]u8 = undefined;
    @memcpy(record[0..saved.len], saved.bytes[0..saved.len]);
    const call = try callReceiver(harness, direction, record[0..saved.len], .normal);
    if (call != .rejected) return error.WrongEpochRecordAccepted;
}

fn step(harness: *Harness, op: Op, garbage_bytes: []const u8) !void {
    switch (op) {
        .noop => {},
        .start_client => try startClient(harness),
        .deliver_client => try deliverWhole(harness, .client_to_server, .normal, .none),
        .deliver_server => try deliverWhole(harness, .server_to_client, .normal, .none),
        .deliver_client_malformed => try deliverWhole(
            harness,
            .client_to_server,
            .normal,
            .malformed,
        ),
        .deliver_server_malformed => try deliverWhole(
            harness,
            .server_to_client,
            .normal,
            .malformed,
        ),
        .deliver_server_short_output => try deliverWhole(
            harness,
            .server_to_client,
            .empty,
            .none,
        ),
        .deliver_client_fragment => try deliverFragment(harness, .client_to_server, .in_order),
        .deliver_server_fragment => try deliverFragment(harness, .server_to_client, .in_order),
        .deliver_client_reordered => try deliverFragment(harness, .client_to_server, .reordered),
        .deliver_server_reordered => try deliverFragment(harness, .server_to_client, .reordered),
        .send_server_flight => try sendServerFlight(harness),
        .send_early_data => try sendEarlyData(harness),
        .send_client_app => try sendApplication(harness, .client_to_server),
        .send_server_app => try sendApplication(harness, .server_to_client),
        .send_client_key_update => try sendKeyUpdate(
            harness,
            .client_to_server,
            .update_not_requested,
        ),
        .send_client_key_update_requested => try sendKeyUpdate(
            harness,
            .client_to_server,
            .update_requested,
        ),
        .send_server_key_update => try sendKeyUpdate(
            harness,
            .server_to_client,
            .update_not_requested,
        ),
        .send_server_key_update_requested => try sendKeyUpdate(
            harness,
            .server_to_client,
            .update_requested,
        ),
        .key_update_flood => try keyUpdateFlood(harness),
        .send_server_ticket => try sendTicket(harness),
        .send_server_ticket_burst => try ticketBurst(harness),
        .send_client_close => try sendClose(harness, .client_to_server),
        .send_server_close => try sendClose(harness, .server_to_client),
        .garbage_client => try garbage(harness, .client_to_server, garbage_bytes),
        .garbage_server => try garbage(harness, .server_to_client, garbage_bytes),
        .replay_client => try replay(harness, .client_to_server),
        .replay_server => try replay(harness, .server_to_client),
    }
    try harness.oracle.check(harness);
}

fn runSmith(smith: *Smith, completion: Completion) !void {
    var hash: u32 = 0x9e3779b9;
    hash = hashInt(hash);
    const scenario = smith.valueWithHash(Scenario, hash);
    if (scenario == .noop or !scenarioSupported(scenario)) return;
    var harness: Harness = undefined;
    try harness.init(scenario);
    defer harness.deinit();
    var count: u8 = 0;
    while (count < max_ops) : (count += 1) {
        hash = hashInt(hash);
        if (smith.eosWithHash(hash)) break;
        hash = hashInt(hash);
        const op = smith.valueWithHash(Op, hash);
        var garbage_buffer: [max_garbage_len]u8 = undefined;
        var garbage_len: u32 = 0;
        if (op == .garbage_client or op == .garbage_server) {
            hash = hashInt(hash);
            garbage_len = smith.sliceWithHash(&garbage_buffer, hash);
        }
        try step(&harness, op, garbage_buffer[0..garbage_len]);
    }
    if (completion == .replay) try harness.oracle.expectComplete(&harness);
}

fn isGarbage(op: Op) bool {
    return op == .garbage_client or op == .garbage_server;
}

fn makeCorpus(comptime scenario: Scenario, comptime ops: []const Op) []const u8 {
    const result = comptime blk: {
        var len = 8;
        for (ops) |op| len += 9 + if (isGarbage(op)) 12 else 0;
        var bytes: [len]u8 = undefined;
        var position = 0;
        mem.writeInt(u64, bytes[position..][0..8], @backingInt(scenario), .little);
        position += 8;
        for (ops) |op| {
            bytes[position] = 0;
            position += 1;
            mem.writeInt(u64, bytes[position..][0..8], @backingInt(op), .little);
            position += 8;
            if (isGarbage(op)) {
                mem.writeInt(u32, bytes[position..][0..4], 7, .little);
                position += 4;
                bytes[position..][0..7].* = .{ 0x17, 0x03, 0x03, 0x00, 0x02, 0xaa, 0xbb };
                position += 7;
            }
        }
        break :blk bytes;
    };
    return &result;
}

const handshake_ops = [_]Op{
    .start_client,
    .deliver_client,
    .deliver_server,
    .send_server_flight,
    .deliver_server,
    .deliver_client,
};

const hrr_ops = [_]Op{
    .start_client,
    .deliver_client_fragment,
    .deliver_server,
    .deliver_client,
    .deliver_server,
    .send_server_flight,
    .deliver_server_fragment,
    .deliver_client_reordered,
};

const early_accept_ops = [_]Op{
    .start_client,
    .deliver_client,
    .deliver_server,
    .send_early_data,
    .deliver_client,
    .send_server_flight,
    .deliver_server,
    .deliver_client,
    .deliver_client,
    .send_client_app,
    .deliver_client,
};

const early_reject_ops = [_]Op{
    .start_client,
    .deliver_client,
    .deliver_server,
    .send_early_data,
    .deliver_client,
    .send_early_data,
    .deliver_client,
    .send_server_flight,
    .deliver_server,
    .deliver_client,
    .send_server_app,
    .deliver_server,
};

const early_hrr_ops = [_]Op{
    .start_client,
    .deliver_client,
    .deliver_server,
    .deliver_client,
    .deliver_server,
    .send_server_flight,
    .deliver_server,
    .deliver_client,
};

const error_retry_ops = [_]Op{
    .start_client,
    .deliver_client_malformed,
    .deliver_client,
    .deliver_server,
    .send_server_flight,
    .deliver_server_short_output,
    .deliver_server,
    .deliver_client,
    .garbage_client,
    .garbage_server,
    .send_client_app,
    .deliver_client,
    .replay_client,
};

const post_ops = [_]Op{
    .start_client,
    .deliver_client,
    .deliver_server,
    .send_server_flight,
    .deliver_server,
    .deliver_client,
    .send_server_ticket_burst,
    .send_client_key_update_requested,
    .deliver_client,
    .deliver_server,
    .send_server_key_update,
    .deliver_server,
    .send_server_key_update_requested,
    .deliver_server,
    .deliver_client,
    .send_client_key_update,
    .deliver_client,
    .key_update_flood,
};

// The scheduled fuzz gate's 12-20 input: a full four-ticket burst, then
// non-empty server application data resets the client's budget, then another
// ticket starts a fresh burst. The remaining tickets restore the post-handshake
// scenario's terminal ticket count before the KeyUpdate flood.
const post_reset_ops = handshake_ops ++ [_]Op{
    .send_server_ticket_burst,
    .send_server_app,
    .deliver_client,
    .deliver_server,
    .send_server_ticket,
    .deliver_server,
    .send_server_ticket,
    .deliver_server,
    .send_server_ticket,
    .deliver_server,
    .send_server_ticket,
    .deliver_server,
    .key_update_flood,
};

// Found by a local fuzz run of this target: application data sent after
// close_notify, in each direction.
const after_close_ops = handshake_ops ++ [_]Op{
    .send_server_close,
    .deliver_server,
    .send_server_app,
    .deliver_server,
    .send_client_close,
    .deliver_client,
    .send_client_app,
    .deliver_client,
};

const corpus = [_][]const u8{
    makeCorpus(.full, &(handshake_ops ++ [_]Op{ .send_client_close, .deliver_client })),
    makeCorpus(.hrr, &hrr_ops),
    makeCorpus(.default_pq, &handshake_ops),
    makeCorpus(.client_auth, &handshake_ops),
    makeCorpus(.early_accept, &early_accept_ops),
    makeCorpus(.early_reject, &early_reject_ops),
    makeCorpus(.early_hrr, &early_hrr_ops),
    makeCorpus(.error_retry, &error_retry_ops),
    makeCorpus(.post_handshake, &post_ops),
    makeCorpus(.post_handshake, &post_reset_ops),
    makeCorpus(.full, &after_close_ops),
};

fn fuzzTarget(_: void, smith: *Smith) anyerror!void {
    try runSmith(smith, .fuzz);
}

// RFC 8446 Appendix A, §4.2.10, §4.4.4, §4.6.3 — generated operation streams
// preserve the model invariants after every accepted and rejected engine call.
test "fuzz: stateful handshake model" {
    try testing.fuzz({}, fuzzTarget, .{ .corpus = &corpus });
}

// The corpus is also a deterministic CI regression suite: replay alone must
// reach each scenario's expected connected, retry, early-data, and flood state.
test "stateful handshake corpus reaches its oracle terminal state" {
    for (corpus) |entry| {
        var smith: Smith = .{ .in = entry };
        try runSmith(&smith, .replay);
    }
}
