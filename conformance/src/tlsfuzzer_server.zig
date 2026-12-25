const std = @import("std");
const crypto = std.crypto;
const print = std.debug.print;
const fmt = std.fmt;
const Io = std.Io;
const IpAddress = Io.net.IpAddress;
const mem = std.mem;

const tls = @import("tls");

const harness = @import("harness.zig");

const hybrid_groups = blk: {
    var groups: [tls.capabilities.hybrid_groups.len]tls.kex.NamedGroup = undefined;
    var count = 0;
    for (tls.capabilities.hybrid_groups) |group| {
        if (!tls.capabilities.supportsHybridGroup(.server, group)) continue;
        groups[count] = group;
        count += 1;
    }
    break :blk groups[0..count].*;
};

const Credential = enum { ecdsa, rsa, mldsa, p521 };
const EarlyDataMode = enum { off, decline, accept };
const ConnectionAction = enum { open, closed };

const ticket_identity = "tlsfuzzer-session-ticket";
const ticket_early_data_limit: u32 = 16384;

/// One process-lifetime ticket is enough for the two-connection tlsfuzzer
/// conversations. Fixed storage keeps ticket ownership in this test harness.
const TicketState = struct {
    mode: EarlyDataMode,
    skip_limit: u32,
    psk: [48]u8 = @splat(0),
    psk_len: u8 = 0,
    cipher_suite: tls.CipherSuite = .aes_128_gcm_sha256,
    alpn: [255]u8 = @splat(0),
    alpn_len: u8 = 0,

    fn lookup(
        context: *anyopaque,
        query: *const tls.ServerHandshake.PskQuery,
        out: *tls.ServerHandshake.PskEntry,
    ) bool {
        const self: *TicketState = @ptrCast(@alignCast(context));
        if (self.psk_len == 0) return false;
        if (!mem.eql(u8, query.identity, ticket_identity)) return false;
        out.* = .init(self.psk[0..self.psk_len], self.cipher_suite);
        out.max_early_data_size = switch (self.mode) {
            .accept => ticket_early_data_limit,
            .off, .decline => null,
        };
        out.alpn = if (self.alpn_len == 0) null else self.alpn[0..self.alpn_len];
        return true;
    }
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and mem.eql(u8, args[1], "--capabilities")) {
        printCapabilities();
        return;
    }
    if (args.len != 1) return error.InvalidArguments;

    const io = init.io;
    const credential = try readCredential(init.environ_map);
    var enabled_hybrid_groups = hybrid_groups;
    var hybrid_group_count = enabled_hybrid_groups.len;
    if (init.environ_map.get("TLS_HYBRID_GROUP")) |selected| {
        hybrid_group_count = 0;
        for (enabled_hybrid_groups) |group| {
            if (mem.eql(u8, selected, @tagName(group))) {
                enabled_hybrid_groups[0] = group;
                hybrid_group_count = 1;
                break;
            }
        }
        if (hybrid_group_count == 0) return error.UnknownHybridGroup;
    }
    var ticket_state: TicketState = .{
        .mode = try readEarlyDataMode(init.environ_map),
        .skip_limit = try readEarlyDataSkipLimit(init.environ_map),
    };
    defer crypto.secureZero(u8, &ticket_state.psk);
    const port = try readPort(init.environ_map);
    const address: IpAddress = try .parse("127.0.0.1", port);
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);

    print("tls tlsfuzzer server listening on 127.0.0.1:{d}\n", .{port});

    while (true) {
        const stream = server.accept(io) catch |err| switch (err) {
            error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => return err,
            else => continue,
        };
        handleConnection(
            io,
            stream,
            credential,
            enabled_hybrid_groups[0..hybrid_group_count],
            &ticket_state,
        ) catch continue;
    }
}

fn printCapabilities() void {
    print("backend={s}\n", .{@tagName(tls.capabilities.active_backend)});
    for (tls.SignatureScheme.supported_handshake) |scheme| {
        printCapability(
            "certificate_verify",
            @tagName(scheme),
            tls.capabilities.supportsCertificateVerifyScheme(scheme),
        );
    }
    // supported_handshake is the default advertisement list, not the full
    // verifier surface. Native also verifies explicit SHA-512 offers.
    printCapability(
        "certificate_verify",
        "rsa_pss_rsae_sha512",
        tls.capabilities.supportsCertificateVerifyScheme(.rsa_pss_rsae_sha512),
    );
    for (tls.SignatureScheme.supported_certificate) |scheme| {
        printCapability(
            "certificate_signature",
            @tagName(scheme),
            tls.capabilities.supportsCertificateSignatureScheme(scheme),
        );
    }
    for ([_]tls.SignatureScheme{ .mldsa44, .mldsa65, .mldsa87 }) |scheme| {
        printCapability(
            "certificate_signature",
            @tagName(scheme),
            tls.capabilities.supportsCertificateSignatureScheme(scheme),
        );
        printCapability(
            "certificate_verify",
            @tagName(scheme),
            tls.capabilities.supportsCertificateVerifyScheme(scheme),
        );
    }
    // RSA-PSS signing is a real key load: the loader fails on a backend that
    // cannot open the key.
    printCapability("private_key", "rsa_pss_rsae_sha256", blk: {
        var key = harness.testRsaSigner() catch break :blk false;
        key.deinit();
        break :blk true;
    });
    // ML-DSA signing is a real key load, not a table lookup: the loader fails
    // when the backend lacks the signing symbols.
    printCapability("private_key", "mldsa65", blk: {
        var key = harness.testMldsaSigner() catch break :blk false;
        key.deinit();
        break :blk true;
    });
    // P-521 signing is fastp-backed on native and provider-backed on libcrypto.
    printCapability("private_key", "p521", blk: {
        var key = harness.testP521Signer() catch break :blk false;
        key.deinit();
        break :blk true;
    });
    const classical_groups = [_]tls.kex.NamedGroup{ .x25519, .secp256r1, .secp384r1 };
    for (classical_groups) |group| {
        printGroupCapability("client", group, tls.capabilities.supportsGroup(.client, group));
        printGroupCapability("server", group, tls.capabilities.supportsGroup(.server, group));
    }
    for (tls.capabilities.hybrid_groups) |group| {
        printGroupCapability("client", group, tls.capabilities.supportsGroup(.client, group));
        printGroupCapability("server", group, tls.capabilities.supportsGroup(.server, group));
    }
}

fn printCapability(comptime family: []const u8, name: []const u8, supported: bool) void {
    print("capability.{s}.{s}={s}\n", .{ family, name, if (supported) "true" else "false" });
}

fn printGroupCapability(
    comptime role: []const u8,
    group: tls.kex.NamedGroup,
    supported: bool,
) void {
    printCapability(role ++ "_group", @tagName(group), supported);
}

fn readCredential(env: *std.process.Environ.Map) !Credential {
    const value = env.get("TLS_CREDENTIAL") orelse return .ecdsa;
    if (mem.eql(u8, value, "ecdsa")) return .ecdsa;
    if (mem.eql(u8, value, "rsa")) return .rsa;
    if (mem.eql(u8, value, "mldsa")) return .mldsa;
    if (mem.eql(u8, value, "p521")) return .p521;
    return error.UnknownCredential;
}

fn readEarlyDataMode(env: *std.process.Environ.Map) !EarlyDataMode {
    const value = env.get("TLS_EARLY_DATA") orelse return .off;
    if (mem.eql(u8, value, "off")) return .off;
    if (mem.eql(u8, value, "decline")) return .decline;
    if (mem.eql(u8, value, "accept")) return .accept;
    return error.UnknownEarlyDataMode;
}

fn readEarlyDataSkipLimit(env: *std.process.Environ.Map) !u32 {
    const value = env.get("TLS_EARLY_DATA_SKIP_LIMIT") orelse
        return tls.frame.max_ciphertext_len;
    return fmt.parseInt(u32, value, 10);
}

fn readPort(env: *std.process.Environ.Map) !u16 {
    if (env.get("PORT")) |value| return fmt.parseInt(u16, value, 10);
    return 4433;
}

fn handleConnection(
    io: Io,
    stream: harness.Stream,
    credential: Credential,
    groups: []const tls.kex.NamedGroup,
    ticket_state: *TicketState,
) !void {
    defer stream.close(io);
    var signer = switch (credential) {
        .ecdsa => try harness.testSigner(),
        .rsa => try harness.testRsaSigner(),
        .mldsa => try harness.testMldsaSigner(),
        .p521 => try harness.testP521Signer(),
    };
    defer signer.deinit();

    // RFC 8446 §5.1 — provide storage for fragmented ClientHello reassembly.
    var reassembly_buf: [tls.ServerHandshake.ch_reassembly_buffer_size]u8 = undefined;
    const cert_chain: []const []const u8 = switch (credential) {
        .ecdsa => &.{harness.testCertDer()},
        .rsa => &.{harness.testRsaCertDer()},
        .mldsa => &.{harness.testMldsaCertDer()},
        .p521 => harness.testP521CertChain(),
    };
    var hs: tls.ServerHandshake = .init(
        .{
            .alpn_protocols = &.{ "http/1.1", "h2" },
            .hybrid_groups = groups,
            .psk_lookup = if (ticket_state.mode == .off) null else .{
                .context = ticket_state,
                .lookup = TicketState.lookup,
            },
            .early_data_skip_limit = ticket_state.skip_limit,
            .credentials = .{ .single = try .init(.init(cert_chain), signer.signer()) },
        },
        .{
            .keypairs = .initWithP256P384(try .generate(), try .generate(), try .generate()),
            .random = harness.randomBytes(io),
            .reassembly = &reassembly_buf,
        },
    );
    defer hs.deinit();
    var in_buf: [tls.frame.header_len + tls.frame.max_ciphertext_len]u8 = undefined;
    var out_buf: [harness.max_wire_record_len]u8 = undefined;
    try serveConnection(io, stream, &hs, ticket_state, &in_buf, &out_buf);
}

fn serveConnection(
    io: Io,
    stream: harness.Stream,
    hs: *tls.ServerHandshake,
    ticket_state: *TicketState,
    in_buf: []u8,
    out_buf: []u8,
) !void {
    while (true) {
        if (hs.isConnected() and ticket_state.mode != .off and ticket_state.psk_len == 0) {
            issueTicket(io, stream, hs, ticket_state, out_buf) catch |err| {
                harness.sendBestEffortAlert(io, hs, stream, err, out_buf);
                return err;
            };
        }
        const record = harness.readRecord(io, stream, in_buf) catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        const event = hs.handleRecord(record, out_buf) catch |err| {
            harness.sendBestEffortAlert(io, hs, stream, err, out_buf);
            return err;
        };
        const action = try handleEvent(io, stream, hs, event, out_buf);
        if (action == .closed) return;
    }
}

fn handleEvent(
    io: Io,
    stream: harness.Stream,
    hs: *tls.ServerHandshake,
    event: tls.ServerHandshake.Event,
    out_buf: []u8,
) !ConnectionAction {
    switch (event) {
        .write => |bytes| {
            try tls.io.writeAll(io, stream, bytes);
            hs.completeWrite();
            if (hs.sendServerFlight(out_buf) catch |err| {
                harness.sendBestEffortAlert(io, hs, stream, err, out_buf);
                return err;
            }) |flight| {
                try tls.io.writeAll(io, stream, flight);
                hs.completeWrite();
            }
        },
        .application_data => |data| {
            // Early application data is deliberately not echoed before the
            // server has application write keys; the negative tests need only
            // its authenticated ordering and accounting behavior.
            if (hs.isConnected()) {
                const response = try hs.sendApplicationData(data, out_buf);
                try tls.io.writeAll(io, stream, response);
                hs.completeWrite();
            }
        },
        .key_update => |update| {
            if (update.response) |bytes| {
                try tls.io.writeAll(io, stream, bytes);
                hs.completeWrite();
            }
        },
        .closed => {
            harness.sendBestEffortCloseNotify(io, hs, stream, out_buf);
            return .closed;
        },
        .none => {},
        .new_session_ticket => return error.UnexpectedEvent,
    }
    return .open;
}

fn issueTicket(
    io: Io,
    stream: harness.Stream,
    hs: *tls.ServerHandshake,
    state: *TicketState,
    out_buf: []u8,
) !void {
    var prepared = try hs.deriveTicketPsk();
    defer prepared.secureZero();
    const record = try hs.sendNewSessionTicket(&prepared, .{
        .ticket_lifetime = 3600,
        .ticket_age_add = 0,
        .ticket = ticket_identity,
        .max_early_data_size = ticket_early_data_limit,
    }, out_buf);
    try tls.io.writeAll(io, stream, record);
    hs.completeWrite();

    @memcpy(state.psk[0..prepared.psk.len], prepared.psk.constSlice());
    state.psk_len = prepared.psk.len;
    state.cipher_suite = prepared.cipher_suite;
    const selected_alpn = hs.selectedAlpnProtocol() orelse "";
    std.debug.assert(selected_alpn.len <= state.alpn.len);
    @memcpy(state.alpn[0..selected_alpn.len], selected_alpn);
    state.alpn_len = @intCast(selected_alpn.len);
}
