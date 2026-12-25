//! #88 finding 2 — allocation-count evidence for the error-queue guards.
//!
//! A dedicated executable, not a test in the shared binary:
//! CRYPTO_set_mem_functions must be installed before the first libcrypto
//! allocation, and the shared test binary has already called libcrypto by
//! the time any test runs. Counting hooks are installed as the first
//! statement of main.
//!
//! What this proves, and what it does not: the hooks count allocations —
//! they never fail, so allocator *exhaustion* and recovery-after-exhaustion
//! (the reporter's symptom class) are NOT reproduced here; that remains
//! embedder-confirmed (#88 open). What is asserted is allocation-count
//! retention: after fully warming the exact failing operation (so the
//! per-thread ERR_STATE and queue-slot caches exist) and explicitly clearing
//! the warmup errors, each further failing guarded call must return the
//! live-allocation count to the baseline snapshot — the memory assertion
//! runs BEFORE the queue assertion so a guard regression that leaves
//! allocated entries queued fails on the memory axis first.
//!
//! The measured operations cover these paths:
//! - Malformed EC public-key rejection.
//! - Per-record AEAD tag rejection.
//! - Encrypted PEM rejection (#114).
//! - Client cleanup before ServerHello after an early-data offer (#121).
//! - Server cleanup after PSK admission and rejected key exchange (#121).
//!
//! Blind spots, explicit: liveCount tracks allocation counts, not bytes —
//! a leak that grows an existing buffer through realloc (same count, more
//! bytes) is invisible; resizing a live allocation changes neither count.
//! The AEAD section exercises the per-record guard on the
//! OpenSSL lane, where EVP pushes nothing on a bad tag, so both its
//! assertions are vacuous there by construction; it exists to catch a
//! future guard change that allocates per record.
//!
//! No tls-owned allocation is involved: the hooks are libc pass-throughs
//! that count, and all buffers are stack-owned. BoringSSL builds skip at
//! comptime because the API is absent. Its err.c uses system malloc directly;
//! queue hygiene still applies there.

const std = @import("std");
const print = std.debug.print;
const mem = std.mem;

const fixtures = @import("fixtures");
/// #114 — the PKCS#8-encrypted form of the RSA fixture key, re-loaded under
/// the counting hooks to measure the declined path.
const encrypted_pkcs8_pem = fixtures.rsa_pss_key_encrypted_pkcs8_pem;
const c = @import("openssl_c");
const tls = @import("tls");

/// Plain globals, not thread-locals: this executable is single-threaded, and
/// the counters only exist to observe libcrypto's allocation behavior here.
var alloc_count: usize = 0;
var free_count: usize = 0;

fn hookMalloc(num: usize, file: ?[*:0]const u8, line: c_int) callconv(.c) ?*anyopaque {
    _ = file;
    _ = line;
    const ptr = std.c.malloc(num) orelse return null;
    alloc_count += 1;
    return ptr;
}

fn hookRealloc(
    addr: ?*anyopaque,
    num: usize,
    file: ?[*:0]const u8,
    line: c_int,
) callconv(.c) ?*anyopaque {
    if (num == 0) {
        hookFree(addr, file, line);
        return null;
    }
    if (addr == null) return hookMalloc(num, file, line);
    // Resizing a live allocation does not change its count.
    return std.c.realloc(addr, num);
}

fn hookFree(addr: ?*anyopaque, file: ?[*:0]const u8, line: c_int) callconv(.c) void {
    _ = file;
    _ = line;
    if (addr != null) free_count += 1;
    std.c.free(addr);
}

fn liveCount() i64 {
    return @as(i64, @intCast(alloc_count)) - @as(i64, @intCast(free_count));
}

const CheckError = error{
    MemHooksRejected,
    HooksNeverObservedAllocation,
    QueueResidue,
    AllocationGrowth,
    UnexpectedBackendResult,
};

/// Run the guarded-EC path: a malformed uncompressed P-256 point
/// (0x04 || 0xff×64), the shape an attacker sends in a bad key_share.
fn failMalformedKeyShare() CheckError!void {
    const secret: tls.p256.SecretKey = .init(@splat(0x01));
    var peer: tls.p256.PublicKey = .{ .data = @splat(0xff) };
    peer.data[0] = 0x04;

    var out: [tls.p256.secret_length]u8 = undefined;
    tls.p256.sharedSecret(secret, peer, &out) catch |err| return switch (err) {
        error.IdentityElement => {},
        error.LibcryptoFailed => error.UnexpectedBackendResult,
    };
    return error.UnexpectedBackendResult;
}

/// Run the per-record AEAD guard path: one good record, then a record with a
/// corrupted tag.
fn failBadTagRecord() CheckError!void {
    const aead: tls.aead.Aead = .{ .aes_128_gcm_sha256 = .init(@splat(0xab)) };
    var ctx: tls.aead.Context = tls.aead.Context.init(&aead) catch
        return error.UnexpectedBackendResult;
    defer ctx.deinit();

    const nonce: tls.aead.Nonce = .init(@splat(0xcd));
    const plaintext = "errq-alloc-check";
    var ciphertext: [plaintext.len]u8 = undefined;
    var tag: tls.aead.Tag = undefined;
    aead.encrypt(&ctx, &ciphertext, &tag, plaintext, "record-header", &nonce) catch
        return error.UnexpectedBackendResult;

    tag.data[0] ^= 0xff;
    var decrypted: [plaintext.len]u8 = undefined;
    _ = aead.decrypt(&ctx, &decrypted, &ciphertext, &tag, "record-header", &nonce) catch |err|
        return switch (err) {
            error.AuthenticationFailed => {},
            else => error.UnexpectedBackendResult,
        };
    return error.UnexpectedBackendResult;
}

/// Run the #114 declined encrypted-PEM load path: an encrypted PKCS#8 fixture
/// with no password input, so the callback declines before any decryption.
fn failEncryptedPemLoad() CheckError!void {
    _ = tls.signature.PrivateKey.fromPem(.rsa_pss_rsae_sha256, encrypted_pkcs8_pem) catch |err|
        return switch (err) {
            error.LibcryptoFailed => {},
            else => error.UnexpectedBackendResult,
        };
    return error.UnexpectedBackendResult;
}

const abort_psk: [32]u8 = @splat(0x42);

fn abortKeyPairs() CheckError!tls.ClientHandshake.KeyPairs {
    const keypair = tls.x25519.KeyPair.generate() catch return error.UnexpectedBackendResult;
    return tls.ClientHandshake.KeyPairs.init(keypair) catch error.UnexpectedBackendResult;
}

fn initAbortTicket(ticket: *tls.ClientHandshake.SessionTicket) void {
    ticket.* = .init(0, 0, .aes_128_gcm_sha256, 1024);
    ticket.identity.appendSliceAssumeCapacity("cleanup-ticket");
    ticket.psk.appendSliceAssumeCapacity(&abort_psk);
}

// RFC 8446 §4.2.10 — early traffic keys exist before any ServerHello arrives.
fn abortEarlyClient() CheckError!void {
    var ticket: tls.ClientHandshake.SessionTicket = undefined;
    initAbortTicket(&ticket);
    defer ticket.secureZero();
    var client: tls.ClientHandshake = .init(.{
        .keypairs = try abortKeyPairs(),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var wire: [4096]u8 = undefined;
    _ = client.startWithPsk(&wire, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
        .early_data = .offer,
    } }) catch return error.UnexpectedBackendResult;
    if (client.state() != .wait_sh or client.early_tx == null) return error.UnexpectedBackendResult;
}

fn lookupAbortPsk(
    context: *anyopaque,
    query: *const tls.ServerHandshake.PskQuery,
    out: *tls.ServerHandshake.PskEntry,
) bool {
    const ticket: *const tls.ClientHandshake.SessionTicket = @ptrCast(@alignCast(context));
    if (!mem.eql(u8, query.identity, ticket.identity.constSlice())) return false;
    out.* = .init(ticket.psk.constSlice(), ticket.cipher_suite);
    out.max_early_data_size = ticket.max_early_data_size;
    return true;
}

// RFC 8446 §4.2.10, §7.4.2 — reject an all-zero shared secret after PSK admission.
fn abortEarlyServer() CheckError!void {
    var ticket: tls.ClientHandshake.SessionTicket = undefined;
    initAbortTicket(&ticket);
    defer ticket.secureZero();
    var client: tls.ClientHandshake = .init(.{
        .keypairs = try abortKeyPairs(),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    // The first flight carries an X25519 share unless the build is
    // approved-only, where P-256 carries it (FIPS 140-3 IG excludes
    // Curve25519 from key agreement). Degenerate whichever one is sent.
    if (comptime tls.capabilities.supportsGroup(.client, .x25519)) {
        client.core.keypairs.?.x25519.public_key = .zero;
    } else {
        client.core.keypairs.?.p256.public_key = .init(@splat(0));
    }
    var client_wire: [4096]u8 = undefined;
    const hello = client.startWithPsk(&client_wire, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
        .early_data = .offer,
    } }) catch
        return error.UnexpectedBackendResult;
    var server: tls.ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &ticket, .lookup = lookupAbortPsk },
        },
        .{
            .keypairs = try abortKeyPairs(),
            .random = .zero,
        },
    );
    defer server.deinit();
    var server_wire: [4096]u8 = undefined;
    _ = server.acceptClientHello(hello, &server_wire) catch |err| {
        // Transactional reset (#160): the failed ClientHello deinits the
        // early key it installed, so early_rx is null and the allocation
        // balance is checked by the baseline comparison, not by deinit.
        // The degenerate first-flight share is an identity element for X25519
        // and a malformed encoding for P-256; either way the reset must hold.
        const expected = if (comptime tls.capabilities.supportsGroup(.client, .x25519))
            error.IdentityElement
        else
            error.MalformedKeyShare;
        if (err != expected or server.state() != .wait_ch or server.early_rx != null)
            return error.UnexpectedBackendResult;
        return;
    };
    return error.UnexpectedBackendResult;
}

// RFC 8446 §4.4.4 — failed client Finished emission releases uninstalled application keys.
fn abortClientFinished() CheckError!void {
    var ticket: tls.ClientHandshake.SessionTicket = undefined;
    initAbortTicket(&ticket);
    defer ticket.secureZero();
    var client: tls.ClientHandshake = .init(.{
        .keypairs = try abortKeyPairs(),
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
    });
    defer client.deinit();
    var server: tls.ServerHandshake = .init(
        .{
            .psk_lookup = .{ .context = &ticket, .lookup = lookupAbortPsk },
        },
        .{
            .keypairs = try abortKeyPairs(),
            .random = .zero,
        },
    );
    defer server.deinit();
    var client_wire: [4096]u8 = undefined;
    var server_wire: [4096]u8 = undefined;
    const hello = client.startWithPsk(&client_wire, .{ .resumption = .{
        .ticket = &ticket,
        .age_ms = 0,
    } }) catch
        return error.UnexpectedBackendResult;
    client.completeWrite();
    const server_hello = server.acceptClientHello(hello, &server_wire) catch
        return error.UnexpectedBackendResult;
    _ = client.handleRecord(server_wire[0..server_hello.len], &client_wire) catch
        return error.UnexpectedBackendResult;
    const flight = (server.sendServerFlight(&server_wire) catch
        return error.UnexpectedBackendResult) orelse return error.UnexpectedBackendResult;
    _ = client.handleRecord(server_wire[0..flight.len], &.{}) catch |err| {
        if (err != error.BufferTooShort or client.state() != .wait_ee)
            return error.UnexpectedBackendResult;
        return;
    };
    return error.UnexpectedBackendResult;
}

// RFC 8446 §4.1.4, RFC 10024 §4.1 — an HRR after a first flight carrying a
// live X25519MLKEM768 share retires that key only when ClientHello2 commits:
// an undersized output rolls the retry back without leaking either the
// first-flight hybrid key or the transient standalone ML-KEM-768 key the
// aborted retry generated.
fn hrrRetireWithKemKeys() CheckError!void {
    const hybrid_group = tls.kex.NamedGroup.x25519_mlkem768;
    if (!tls.capabilities.supportsHybridGroup(.client, hybrid_group) or
        !tls.capabilities.supportsHybridGroup(.server, hybrid_group) or
        !tls.capabilities.supportsKemGroup(.client, .mlkem768) or
        !tls.capabilities.supportsKemGroup(.server, .mlkem768)) return;

    const hybrid_groups = [_]tls.kex.NamedGroup{hybrid_group};
    const kem_groups = [_]tls.kex.NamedGroup{.mlkem768};
    var client_leaf_storage: [tls.ClientHandshake.leaf_key_storage_len]u8 = undefined;
    const client_x25519 = tls.x25519.KeyPair.generate() catch
        return error.UnexpectedBackendResult;
    var client_keypairs: tls.ClientHandshake.KeyPairs =
        tls.ClientHandshake.KeyPairs.init(client_x25519) catch
            return error.UnexpectedBackendResult;
    defer client_keypairs.secureZero();
    var client: tls.ClientHandshake = .init(.{
        .leaf_key_storage = &client_leaf_storage,
        .keypairs = client_keypairs,
        .host_name = null,
        .now_sec = 0,
        .random = .zero,
        .insecure_no_chain_anchor = true,
        .hybrid = .{
            .supported_groups = &hybrid_groups,
            .initial_key_share = hybrid_group,
        },
        .kem_groups = &kem_groups,
        .key_share_groups = &hybrid_groups,
    });
    defer client.deinit();
    var client_out: [4096]u8 = undefined;
    const ch1 = client.start(&client_out) catch return error.UnexpectedBackendResult;
    client.completeWrite();

    const server_x25519 = tls.x25519.KeyPair.generate() catch
        return error.UnexpectedBackendResult;
    var server_keypairs: tls.ServerHandshake.KeyPairs =
        tls.ServerHandshake.KeyPairs.init(server_x25519) catch
            return error.UnexpectedBackendResult;
    defer server_keypairs.secureZero();
    server_keypairs.p256 = tls.p256.KeyPair.generateDeterministic(.init(@splat(0x54))) catch
        return error.UnexpectedBackendResult;
    var server: tls.ServerHandshake = .init(
        .{ .kem_groups = &kem_groups },
        .{ .keypairs = server_keypairs, .random = .zero },
    );
    defer server.deinit();
    var server_out: [4096]u8 = undefined;
    const hrr = server.acceptClientHello(ch1, &server_out) catch
        return error.UnexpectedBackendResult;
    var hrr_buf: [512]u8 = undefined;
    if (hrr.len > hrr_buf.len) return error.UnexpectedBackendResult;
    const hrr_len = hrr.len;
    @memcpy(hrr_buf[0..hrr_len], hrr);

    var first: [512]u8 = undefined;
    @memcpy(first[0..hrr_len], hrr_buf[0..hrr_len]);
    var short_out: [64]u8 = undefined;
    if (client.handleRecord(first[0..hrr_len], &short_out)) |_| {
        return error.UnexpectedBackendResult;
    } else |err| {
        if (err != error.BufferTooShort) return error.UnexpectedBackendResult;
    }
    if (client.state() != .wait_sh) return error.UnexpectedBackendResult;

    var retry: [512]u8 = undefined;
    @memcpy(retry[0..hrr_len], hrr_buf[0..hrr_len]);
    const ch2_event = client.handleRecord(retry[0..hrr_len], &client_out) catch
        return error.UnexpectedBackendResult;
    const ch2 = switch (ch2_event) {
        .write => |record| record,
        else => return error.UnexpectedBackendResult,
    };
    client.completeWrite();
    const sh_record = server.acceptClientHello(ch2, &server_out) catch
        return error.UnexpectedBackendResult;
    _ = client.handleRecord(server_out[0..sh_record.len], &client_out) catch
        return error.UnexpectedBackendResult;

    var signer = tls.signature.PrivateKey.fromP256Scalar(fixtures.server_ecdsa_scalar[0..32]) catch
        return error.UnexpectedBackendResult;
    defer signer.deinit();
    server.server_credentials = .{ .single = tls.ServerHandshake.Credentials.init(
        .init(&.{&fixtures.server_ecdsa_cert_der}),
        signer.signer(),
    ) catch return error.UnexpectedBackendResult };
    const flight = (server.sendServerFlight(&server_out) catch
        return error.UnexpectedBackendResult) orelse return error.UnexpectedBackendResult;
    server.completeWrite();
    const flight_event = client.handleRecord(server_out[0..flight.len], &client_out) catch
        return error.UnexpectedBackendResult;
    const client_finished = switch (flight_event) {
        .write => |record| record,
        else => return error.UnexpectedBackendResult,
    };
    client.completeWrite();
    server.processClientFinished(client_out[0..client_finished.len]) catch
        return error.UnexpectedBackendResult;
    if (!client.isConnected() or !server.isConnected())
        return error.UnexpectedBackendResult;
}

/// One measured round of `op`: memory back to baseline first (the
/// load-bearing axis — entries left queued hold their allocations), queue
/// empty second.
fn checkRound(op: fn () CheckError!void, baseline: i64) CheckError!void {
    try op();
    if (liveCount() != baseline) return error.AllocationGrowth;
    if (c.ERR_peek_error() != 0) return error.QueueResidue;
}

// BoringSSL must return from main at comptime before this function is analyzed.
// Its headers do not declare CRYPTO_set_mem_functions.
fn runChecks() CheckError!void {
    // Hooks first, before any libcrypto call can allocate.
    if (c.CRYPTO_set_mem_functions(hookMalloc, hookRealloc, hookFree) != 1)
        return error.MemHooksRejected;

    // Warm the exact EC failing operation past the ring size (16 slots) so
    // the ERR_STATE and every queue-slot cache exist, then explicitly clear
    // the warmup errors and snapshot the baseline.
    var round: usize = 0;
    while (round < 20) : (round += 1) try failMalformedKeyShare();
    if (alloc_count == 0) return error.HooksNeverObservedAllocation;
    c.ERR_clear_error();
    const ec_baseline = liveCount();

    round = 0;
    while (round < 100) : (round += 1) try checkRound(failMalformedKeyShare, ec_baseline);

    // Same shape for the per-record AEAD guard path: one warmup round
    // absorbs first-use lazy initialization inside libcrypto, clear, then
    // measured rounds.
    try failBadTagRecord();
    c.ERR_clear_error();
    const aead_baseline = liveCount();

    round = 0;
    while (round < 100) : (round += 1) try checkRound(failBadTagRecord, aead_baseline);

    // #114 — the declined encrypted-PEM load parses and then abandons libcrypto
    // state, so repeated failures must not grow the live-allocation count
    // either. A handful of warmup rounds, because this path allocates more
    // than the primitives above.
    round = 0;
    while (round < 5) : (round += 1) try failEncryptedPemLoad();
    c.ERR_clear_error();
    const pem_baseline = liveCount();

    round = 0;
    while (round < 100) : (round += 1) try checkRound(failEncryptedPemLoad, pem_baseline);

    try abortEarlyClient();
    const client_baseline = liveCount();
    print("errq-alloc-check: early client abort\n", .{});
    for (0..100) |_| try checkRound(abortEarlyClient, client_baseline);

    try abortEarlyServer();
    const server_baseline = liveCount();
    print("errq-alloc-check: early server abort\n", .{});
    for (0..100) |_| try checkRound(abortEarlyServer, server_baseline);

    try abortClientFinished();
    const finished_baseline = liveCount();
    print("errq-alloc-check: client Finished abort\n", .{});
    for (0..100) |_| try checkRound(abortClientFinished, finished_baseline);

    try hrrRetireWithKemKeys();
    const hrr_baseline = liveCount();
    print("errq-alloc-check: HRR KEM key retire\n", .{});
    for (0..100) |_| try checkRound(hrrRetireWithKemKeys, hrr_baseline);
}

pub fn main() void {
    const active = tls.capabilities.active_backend;
    if (comptime active == .boringssl) {
        print("errq-alloc-check: skipped for {s}\n", .{@tagName(active)});
        return;
    }

    runChecks() catch |err| {
        print("errq-alloc-check: FAILED: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };

    print(
        "errq-alloc-check: ok (allocs {d}, frees {d}, live {d})\n",
        .{ alloc_count, free_count, liveCount() },
    );
}
