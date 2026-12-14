//! RFC 5280 §6 and RFC 8446 §4.4.2 — differential full-chain verification
//! against the selected libcrypto family's X509_verify_cert. The oracle and the
//! engine receive identical DER, trust anchors, time, purpose, and hostname.
//! A chain accepted by the engine and rejected by libcrypto is always a failure.

const std = @import("std");
const assert = std.debug.assert;
const print = std.debug.print;
const math = std.math;
const mem = std.mem;
const testing = std.testing;

const fixtures = @import("fixtures");
const c = @import("openssl_c");

const certificate = @import("../certificate.zig");
const Certificate = @import("../certificate_parser.zig");
const DerElement = Certificate.der.Element;
const fuzz_compat = @import("../fuzz_compat.zig");

const Purpose = enum {
    server,
    client,
};

const Verdict = union(enum) {
    accepted,
    rejected: c_long,
};

const EngineVerdict = union(enum) {
    accepted,
    rejected: certificate.ParseError,
};

const OracleError = error{
    InvalidEncoding,
    LibcryptoFailed,
};

const HarnessError = error{
    OutOfMemory,
    BufferTooShort,
    RequestContextTooLong,
};

const DifferentialError = OracleError || HarnessError || error{
    FalseAccept,
    OracleDivergence,
    DifferentialDivergence,
    StaleStricterAllowlist,
};

const Expectation = enum {
    both_accept,
    both_reject,
    tls_rejects,
};

const Case = struct {
    name: []const u8,
    root: []const u8,
    chain: []const []const u8,
    now_sec: i64,
    purpose: Purpose = .server,
    host_name: ?[]const u8 = null,
    expectation: Expectation = .both_accept,
};

const OpenSslChain = struct {
    leaf: *c.X509,
    untrusted: *c.struct_stack_st_X509,

    fn deinit(self: *OpenSslChain) void {
        c.X509_free(self.leaf);
        opensslFreeChainStack(self.untrusted);
        self.* = undefined;
    }
};

fn opensslFreeChainStack(stack: *c.struct_stack_st_X509) void {
    // Raw pop/free avoids OpenSSL's untranslatable sk_X509 macro and AWS-LC's
    // different free-function typedef while preserving the same ownership.
    for (0..max_chain_len) |_| {
        const item = c.OPENSSL_sk_pop(@ptrCast(stack)) orelse break;
        c.X509_free(@ptrCast(item));
    }
    assert(c.OPENSSL_sk_num(@ptrCast(stack)) == 0);
    c.OPENSSL_sk_free(@ptrCast(stack));
}

fn opensslParseDer(der: []const u8) OracleError!*c.X509 {
    if (der.len > math.maxInt(c_long)) return error.InvalidEncoding;
    var cursor: ?[*]const u8 = der.ptr;
    const parsed = c.d2i_X509(null, &cursor, @intCast(der.len)) orelse
        return error.InvalidEncoding;
    errdefer c.X509_free(parsed);
    if (cursor != der.ptr + der.len) return error.InvalidEncoding;
    return parsed;
}

fn opensslAddRoots(store: *c.X509_STORE, roots: []const []const u8) OracleError!void {
    for (roots) |root_der| {
        const root = try opensslParseDer(root_der);
        defer c.X509_free(root);
        // X509_STORE_add_cert takes its own reference on success.
        if (c.X509_STORE_add_cert(store, root) != 1) return error.LibcryptoFailed;
    }
}

fn opensslParseChain(chain: []const []const u8) OracleError!OpenSslChain {
    if (chain.len == 0) return error.InvalidEncoding;
    const leaf = try opensslParseDer(chain[0]);
    errdefer c.X509_free(leaf);
    const raw_stack = c.OPENSSL_sk_new_null() orelse return error.LibcryptoFailed;
    const untrusted: *c.struct_stack_st_X509 = @ptrCast(raw_stack);
    errdefer opensslFreeChainStack(untrusted);
    for (chain[1..]) |der| {
        const parsed = try opensslParseDer(der);
        // The stack owns this reference after a successful push.
        if (c.OPENSSL_sk_push(@ptrCast(untrusted), @ptrCast(parsed)) == 0) {
            c.X509_free(parsed);
            return error.LibcryptoFailed;
        }
    }
    return .{ .leaf = leaf, .untrusted = untrusted };
}

fn opensslPurpose(purpose: Purpose) c_int {
    return switch (purpose) {
        .server => c.X509_PURPOSE_SSL_SERVER,
        .client => c.X509_PURPOSE_SSL_CLIENT,
    };
}

fn opensslSetHost(ctx: *c.X509_STORE_CTX, host_name: ?[]const u8) OracleError!void {
    const name = host_name orelse return;
    const parameters = c.X509_STORE_CTX_get0_param(ctx) orelse
        return error.LibcryptoFailed;
    if (c.X509_VERIFY_PARAM_set1_host(parameters, name.ptr, name.len) != 1)
        return error.LibcryptoFailed;
}

/// Run libcrypto path validation with explicit trusted-first path building.
/// The untrusted stack goes directly to X509_STORE_CTX_init because BoringSSL
/// does not provide X509_STORE_CTX_set0_untrusted.
fn opensslVerifyChain(
    roots: []const []const u8,
    chain: []const []const u8,
    now_sec: i64,
    purpose: Purpose,
    host_name: ?[]const u8,
) OracleError!Verdict {
    _ = c.ERR_set_mark();
    defer _ = c.ERR_pop_to_mark();
    const store = c.X509_STORE_new() orelse return error.LibcryptoFailed;
    defer c.X509_STORE_free(store);
    try opensslAddRoots(store, roots);
    if (c.X509_STORE_set_flags(store, c.X509_V_FLAG_TRUSTED_FIRST) != 1)
        return error.LibcryptoFailed;

    var parsed_chain = try opensslParseChain(chain);
    defer parsed_chain.deinit();
    const ctx = c.X509_STORE_CTX_new() orelse return error.LibcryptoFailed;
    defer c.X509_STORE_CTX_free(ctx);
    if (c.X509_STORE_CTX_init(
        ctx,
        store,
        parsed_chain.leaf,
        @ptrCast(parsed_chain.untrusted),
    ) != 1) return error.LibcryptoFailed;
    const pinned_time: c.time_t = @intCast(now_sec);
    c.X509_STORE_CTX_set_time(ctx, 0, pinned_time);
    if (c.X509_STORE_CTX_set_purpose(ctx, opensslPurpose(purpose)) != 1)
        return error.LibcryptoFailed;
    try opensslSetHost(ctx, host_name);
    if (c.X509_verify_cert(ctx) == 1) return .accepted;
    return .{ .rejected = c.X509_STORE_CTX_get_error(ctx) };
}

fn opensslVerdict(
    roots: []const []const u8,
    chain: []const []const u8,
    now_sec: i64,
    purpose: Purpose,
    host_name: ?[]const u8,
) OracleError!Verdict {
    return opensslVerifyChain(roots, chain, now_sec, purpose, host_name) catch |err|
        switch (err) {
            // DER decoding rejects before a store context exists, so there is
            // no X509_STORE_CTX_get_error code to report for this input.
            error.InvalidEncoding => .{ .rejected = c.X509_V_ERR_UNSPECIFIED },
            error.LibcryptoFailed => error.LibcryptoFailed,
        };
}

fn addRoot(
    bundle: *Certificate.Bundle,
    root_der: []const u8,
    now_sec: i64,
) HarnessError!EngineVerdict {
    const start: u32 = @intCast(bundle.bytes.items.len);
    bundle.bytes.appendSlice(testing.allocator, root_der) catch
        return error.OutOfMemory;
    bundle.parseCert(testing.allocator, start, now_sec) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .rejected = @errorCast(err) },
    };
    return .accepted;
}

fn tlsVerifyChain(
    roots: []const []const u8,
    chain: []const []const u8,
    now_sec: i64,
    purpose: Purpose,
    host_name: ?[]const u8,
) HarnessError!EngineVerdict {
    var bundle: Certificate.Bundle = .empty;
    defer bundle.deinit(testing.allocator);
    for (roots) |root| {
        switch (try addRoot(&bundle, root, now_sec)) {
            .accepted => {},
            .rejected => |err| return .{ .rejected = err },
        }
    }
    var message_buffer: [96 * 1024]u8 = undefined;
    const message = try certificate.encode(&message_buffer, "", chain);
    var policy: certificate.Policy = .init;
    policy.bundle = &bundle;
    policy.now_sec = now_sec;
    policy.host_name = host_name;
    policy.leaf_usage = switch (purpose) {
        .server => .server_auth,
        .client => .client_auth,
    };
    switch (purpose) {
        .server => _ = certificate.parse(message, policy) catch |err|
            return .{ .rejected = err },
        .client => _ = certificate.parseClientChain(message, "", policy) catch |err|
            return .{ .rejected = err },
    }
    return .accepted;
}

const ValidityBoundary = enum {
    none,
    not_after_equal,
};

fn inclusiveValidity(
    certs_der: []const []const u8,
    now_sec: i64,
    boundary: *ValidityBoundary,
) bool {
    for (certs_der) |der| {
        const parsed = (Certificate{ .buffer = der, .index = 0 }).parse() catch
            return false;
        if (now_sec < parsed.validity.not_before) return false;
        if (now_sec > parsed.validity.not_after) return false;
        if (now_sec == parsed.validity.not_after) boundary.* = .not_after_equal;
    }
    return true;
}

fn isInclusiveNotAfterDivergence(
    roots: []const []const u8,
    chain: []const []const u8,
    now_sec: i64,
    openssl_error: c_long,
) bool {
    if (openssl_error != c.X509_V_ERR_CERT_HAS_EXPIRED) return false;
    var boundary: ValidityBoundary = .none;
    if (!inclusiveValidity(roots, now_sec, &boundary)) return false;
    if (!inclusiveValidity(chain, now_sec, &boundary)) return false;
    // RFC 5280 §4.1.2.5 defines notBefore through notAfter as inclusive.
    // OpenSSL alone rejects the exact final second; no later expiry is allowed.
    return boundary == .not_after_equal;
}

fn expectCase(case: *const Case) DifferentialError!void {
    const roots = [_][]const u8{case.root};
    const oracle = try opensslVerifyChain(
        &roots,
        case.chain,
        case.now_sec,
        case.purpose,
        case.host_name,
    );
    const engine = try tlsVerifyChain(
        &roots,
        case.chain,
        case.now_sec,
        case.purpose,
        case.host_name,
    );
    switch (oracle) {
        .rejected => |code| switch (engine) {
            .accepted => {
                if (isInclusiveNotAfterDivergence(&roots, case.chain, case.now_sec, code))
                    return;
                print("false accept: {s}; OpenSSL error {d}\n", .{ case.name, code });
                return error.FalseAccept;
            },
            .rejected => switch (case.expectation) {
                .both_reject, .tls_rejects => {},
                .both_accept => {
                    print("oracle unexpectedly rejected: {s}; error {d}\n", .{ case.name, code });
                    return error.OracleDivergence;
                },
            },
        },
        .accepted => switch (case.expectation) {
            .both_reject => {
                print("oracle unexpectedly accepted: {s}\n", .{case.name});
                return error.OracleDivergence;
            },
            .both_accept => switch (engine) {
                .accepted => {},
                .rejected => |err| {
                    print("false reject: {s}; engine error {t}\n", .{ case.name, err });
                    return error.DifferentialDivergence;
                },
            },
            .tls_rejects => switch (engine) {
                .accepted => return error.StaleStricterAllowlist,
                .rejected => {},
            },
        },
    }
}

// RFC 5280 §4.1 — Certificate, tbsCertificate, and both AlgorithmIdentifiers
// are constructed SEQUENCEs. Changing any of those tags to SET must reject the
// certificate before signature or chain policy can accept it.
test "certificate sequence fields reject SET tags" {
    var bytes: [fixtures.chain_leaf_der.len]u8 = fixtures.chain_leaf_der;
    const outer = try DerElement.parse(&bytes, 0);
    const tbs = try DerElement.parse(&bytes, outer.slice.start);
    const version = try DerElement.parse(&bytes, tbs.slice.start);
    const serial = if (@as(u8, @bitCast(version.identifier)) == 0xa0)
        try DerElement.parse(&bytes, version.slice.end)
    else
        version;
    for ([_]u32{
        0,
        outer.slice.start,
        serial.slice.end,
        tbs.slice.end,
    }) |offset| {
        const original = bytes[offset];
        bytes[offset] = 0x31;
        try testing.expectError(
            error.CertificateFieldHasWrongDataType,
            Certificate.parse(.{ .buffer = &bytes, .index = 0 }),
        );
        bytes[offset] = original;
    }
}

const public_now = fixtures.public_chain_now_sec;
const generated_now: i64 = 1_800_000_000;
const nc_now: i64 = 1_782_864_000;

const differential_cases = [_]Case{
    .{
        .name = "public_google",
        .root = &fixtures.public_globalsign_root_der,
        .chain = &.{
            &fixtures.public_google_leaf_der,
            &fixtures.public_google_intermediate_der,
            &fixtures.public_gts_cross_root_der,
        },
        .now_sec = public_now,
        .host_name = "google.com",
    },
    .{
        .name = "public_cloudflare",
        .root = &fixtures.public_globalsign_root_der,
        .chain = &.{
            &fixtures.public_cloudflare_leaf_der,
            &fixtures.public_cloudflare_intermediate_der,
            &fixtures.public_gts_cross_root_der,
        },
        .now_sec = public_now,
        .host_name = "www.cloudflare.com",
    },
    .{
        .name = "public_example",
        .root = &fixtures.public_aaa_root_der,
        .chain = &.{
            &fixtures.public_example_leaf_der,
            &fixtures.public_example_intermediate_der,
            &fixtures.public_example_transit_der,
            &fixtures.public_example_cross_root_der,
        },
        .now_sec = public_now,
        .host_name = "example.com",
    },
    .{
        .name = "chain_valid",
        .root = &fixtures.chain_root_der,
        .chain = &.{ &fixtures.chain_leaf_der, &fixtures.chain_intermediate_der },
        .now_sec = 1_780_300_000,
        .host_name = "chain.test",
    },
    .{
        .name = "eku_email_issuer",
        .root = &fixtures.eku_root_der,
        .chain = &.{ &fixtures.eku_leaf_server_der, &fixtures.eku_inter_email_der },
        .now_sec = generated_now,
        .host_name = "victim.test",
        .expectation = .both_reject,
    },
    .{
        .name = "eku_plain_issuer",
        .root = &fixtures.eku_root_der,
        .chain = &.{ &fixtures.eku_leaf_plain_der, &fixtures.eku_inter_plain_der },
        .now_sec = generated_now,
        .host_name = "victim.test",
    },
    .{
        .name = "eku_client_wrong_issuer",
        .root = &fixtures.eku_root_der,
        .chain = &.{ &fixtures.eku_leaf_client_der, &fixtures.eku_inter_serverauth_der },
        .now_sec = generated_now,
        .purpose = .client,
        .expectation = .both_reject,
    },
    .{
        .name = "eku_client_plain_issuer",
        .root = &fixtures.eku_root_der,
        .chain = &.{
            &fixtures.eku_leaf_client_plain_der,
            &fixtures.eku_inter_plain_der,
        },
        .now_sec = generated_now,
        .purpose = .client,
    },
    // RFC 5280 §4.2.1.12 restricts the anchor's EKU for this purpose. OpenSSL
    // and AWS-LC reject; BoringSSL accepts, while the engine remains stricter.
    .{
        .name = "eku_email_anchor",
        .root = &fixtures.eku_root_email_only_der,
        .chain = &.{
            &fixtures.eku_anchor_email_leaf_der,
            &fixtures.eku_anchor_email_inter_der,
        },
        .now_sec = generated_now,
        .host_name = "victim.test",
        .expectation = .tls_rejects,
    },
    .{
        .name = "nc_allowed",
        .root = &fixtures.nc_root_der,
        .chain = &.{ &fixtures.nc_leaf_allowed_der, &fixtures.nc_intermediate_der },
        .now_sec = nc_now,
        .host_name = "ok.example.com",
    },
    .{
        .name = "nc_excluded",
        .root = &fixtures.nc_root_der,
        .chain = &.{ &fixtures.nc_leaf_excluded_der, &fixtures.nc_intermediate_der },
        .now_sec = nc_now,
        .host_name = "bad.example.com",
        .expectation = .both_reject,
    },
    .{
        .name = "nc_outside",
        .root = &fixtures.nc_root_der,
        .chain = &.{ &fixtures.nc_leaf_outside_der, &fixtures.nc_intermediate_der },
        .now_sec = nc_now,
        .host_name = "other.test",
        .expectation = .both_reject,
    },
    .{
        .name = "nc_empty_excluded_154",
        .root = &fixtures.eku_root_der,
        .chain = &.{
            &fixtures.nc_empty_excluded_leaf_der,
            &fixtures.nc_empty_excluded_intermediate_der,
        },
        .now_sec = generated_now,
        .host_name = "victim.example",
        .expectation = .both_reject,
    },
    .{
        .name = "nc_empty_permitted_154",
        .root = &fixtures.eku_root_der,
        .chain = &.{
            &fixtures.nc_empty_permitted_leaf_der,
            &fixtures.nc_empty_permitted_intermediate_der,
        },
        .now_sec = generated_now,
        .host_name = "victim.example",
    },
    .{
        .name = "pathlen_zero_reject",
        .root = &fixtures.pathlen_root_der,
        .chain = &.{
            &fixtures.pathlen_below_zero_leaf_der,
            &fixtures.pathlen_below_zero_inter_der,
            &fixtures.pathlen_zero_inter_der,
        },
        .now_sec = generated_now,
        .host_name = "below-zero.test",
        .expectation = .both_reject,
    },
    .{
        .name = "pathlen_ca_target",
        .root = &fixtures.pathlen_root_der,
        .chain = &.{ &fixtures.pathlen_ca_target_der, &fixtures.pathlen_zero_inter_der },
        .now_sec = generated_now,
        .host_name = "catarget.test",
    },
    .{
        .name = "pathlen_one_reject",
        .root = &fixtures.pathlen_root_der,
        .chain = &.{
            &fixtures.pathlen_one_deep_leaf_der,
            &fixtures.pathlen_one_deep_inter_der,
            &fixtures.pathlen_one_mid_inter_der,
            &fixtures.pathlen_one_inter_der,
        },
        .now_sec = generated_now,
        .host_name = "one-deep.test",
        .expectation = .both_reject,
    },
    .{
        .name = "pathlen_one_accept",
        .root = &fixtures.pathlen_root_der,
        .chain = &.{
            &fixtures.pathlen_one_leaf_der,
            &fixtures.pathlen_one_mid_inter_der,
            &fixtures.pathlen_one_inter_der,
        },
        .now_sec = generated_now,
        .host_name = "one.test",
    },
    .{
        .name = "pathlen_absent",
        .root = &fixtures.pathlen_root_der,
        .chain = &.{
            &fixtures.pathlen_absent_leaf_der,
            &fixtures.pathlen_absent_b_inter_der,
            &fixtures.pathlen_absent_a_inter_der,
        },
        .now_sec = generated_now,
        .host_name = "absent.test",
    },
    .{
        .name = "pathlen_multi_reject",
        .root = &fixtures.pathlen_root_der,
        .chain = &.{
            &fixtures.pathlen_multi_deep_leaf_der,
            &fixtures.pathlen_multi_deep_inter_der,
            &fixtures.pathlen_multi_inner_inter_der,
            &fixtures.pathlen_multi_outer_inter_der,
        },
        .now_sec = generated_now,
        .host_name = "multi-deep.test",
        .expectation = .both_reject,
    },
    .{
        .name = "pathlen_multi_accept",
        .root = &fixtures.pathlen_root_der,
        .chain = &.{
            &fixtures.pathlen_multi_leaf_der,
            &fixtures.pathlen_multi_inner_inter_der,
            &fixtures.pathlen_multi_outer_inter_der,
        },
        .now_sec = generated_now,
        .host_name = "multi.test",
    },
    .{
        .name = "pathlen_self_issued",
        .root = &fixtures.pathlen_root_der,
        .chain = &.{
            &fixtures.pathlen_self_issued_leaf_der,
            &fixtures.pathlen_self_issued_inter_der,
            &fixtures.pathlen_zero_inter_der,
        },
        .now_sec = generated_now,
        .host_name = "selfissued.test",
    },
    .{
        .name = "pathlen_below_self_issued",
        .root = &fixtures.pathlen_root_der,
        .chain = &.{
            &fixtures.pathlen_below_si_leaf_der,
            &fixtures.pathlen_below_si_inter_der,
            &fixtures.pathlen_self_issued_inter_der,
            &fixtures.pathlen_zero_inter_der,
        },
        .now_sec = generated_now,
        .host_name = "below-si.test",
        .expectation = .both_reject,
    },
    // RFC 5280 §6.2 permits applying an anchor's path-length constraint as
    // local policy. OpenSSL and the engine reject; AWS-LC accepts this row.
    .{
        .name = "pathlen_anchor_reject",
        .root = &fixtures.pathlen_root_plc1_der,
        .chain = &.{
            &fixtures.pathlen_anchor_deep_leaf_der,
            &fixtures.pathlen_anchor_deep_inter_der,
            &fixtures.pathlen_anchor_mid_inter_der,
        },
        .now_sec = generated_now,
        .host_name = "anchor-deep.test",
        .expectation = .tls_rejects,
    },
    .{
        .name = "pathlen_anchor_accept",
        .root = &fixtures.pathlen_root_plc1_der,
        .chain = &.{
            &fixtures.pathlen_anchor_leaf_der,
            &fixtures.pathlen_anchor_mid_inter_der,
        },
        .now_sec = generated_now,
        .host_name = "anchor.test",
    },
    .{
        .name = "pathlen_cross_trusted_first",
        .root = &fixtures.pathlen_crosssign_root_der,
        .chain = &.{
            &fixtures.pathlen_cross_leaf_der,
            &fixtures.pathlen_cross_deep_inter_der,
            &fixtures.pathlen_cross_mid_inter_der,
            &fixtures.pathlen_cross_root_cross_der,
        },
        .now_sec = generated_now,
        .host_name = "cross.test",
    },
    .{
        .name = "pathlen_cross_in_path",
        .root = &fixtures.pathlen_crosssign_untrusted_der,
        .chain = &.{
            &fixtures.pathlen_cross_leaf_der,
            &fixtures.pathlen_cross_deep_inter_der,
            &fixtures.pathlen_cross_mid_inter_der,
            &fixtures.pathlen_cross_root_cross_der,
        },
        .now_sec = generated_now,
        .host_name = "cross.test",
        .expectation = .both_reject,
    },
    .{
        .name = "pathlen_client_reject",
        .root = &fixtures.pathlen_root_der,
        .chain = &.{
            &fixtures.pathlen_client_below_zero_leaf_der,
            &fixtures.pathlen_below_zero_inter_der,
            &fixtures.pathlen_zero_inter_der,
        },
        .now_sec = generated_now,
        .purpose = .client,
        .expectation = .both_reject,
    },
    .{
        .name = "pathlen_client_accept",
        .root = &fixtures.pathlen_root_der,
        .chain = &.{
            &fixtures.pathlen_client_zero_leaf_der,
            &fixtures.pathlen_zero_inter_der,
        },
        .now_sec = generated_now,
        .purpose = .client,
    },
    .{
        .name = "crosssigned_trusted_first",
        .root = &fixtures.crosssigned_root_der,
        .chain = &.{
            &fixtures.crosssigned_leaf_der,
            &fixtures.crosssigned_intermediate_der,
            &fixtures.crosssigned_root_cross_der,
        },
        .now_sec = generated_now,
        .host_name = "cross.test",
    },
    .{
        .name = "audit_s5_non_ca_issuer",
        .root = &fixtures.audit_s5_root_der,
        .chain = &.{ &fixtures.audit_s5_leaf_der, &fixtures.audit_s5_issuer_der },
        .now_sec = generated_now,
        .host_name = "victim.test",
        .expectation = .both_reject,
    },
    .{
        .name = "extension_critical_122",
        .root = &fixtures.critical_root_der,
        .chain = &.{&fixtures.extension_critical_der},
        .now_sec = generated_now,
        .expectation = .both_reject,
    },
    .{
        .name = "extension_valid",
        .root = &fixtures.critical_root_der,
        .chain = &.{&fixtures.extension_valid_der},
        .now_sec = generated_now,
        .host_name = "critical.test",
    },
    .{
        .name = "extension_ignored",
        .root = &fixtures.critical_root_der,
        .chain = &.{&fixtures.extension_ignored_der},
        .now_sec = generated_now,
        .host_name = "critical.test",
    },
    .{
        .name = "extension_san_application",
        .root = &fixtures.critical_root_der,
        .chain = &.{&fixtures.extension_san_application_der},
        .now_sec = generated_now,
        .host_name = "critical.test",
        .expectation = .both_reject,
    },
    .{
        .name = "extension_san_context",
        .root = &fixtures.critical_root_der,
        .chain = &.{&fixtures.extension_san_context_der},
        .now_sec = generated_now,
        .host_name = "critical.test",
        .expectation = .both_reject,
    },
    .{
        .name = "extension_san_private",
        .root = &fixtures.critical_root_der,
        .chain = &.{&fixtures.extension_san_private_der},
        .now_sec = generated_now,
        .host_name = "critical.test",
        .expectation = .both_reject,
    },
    .{
        .name = "extension_san_set",
        .root = &fixtures.critical_root_der,
        .chain = &.{&fixtures.extension_san_set_der},
        .now_sec = generated_now,
        .host_name = "critical.test",
        .expectation = .both_reject,
    },
    // RFC 5280 §4.2.1.6 requires a constructed GeneralNames SEQUENCE. OpenSSL
    // accepts and BoringSSL rejects; the engine intentionally rejects both.
    .{
        .name = "extension_san_primitive",
        .root = &fixtures.critical_root_der,
        .chain = &.{&fixtures.extension_san_primitive_der},
        .now_sec = generated_now,
        .host_name = "critical.test",
        .expectation = .tls_rejects,
    },
    // RFC 4055 §3.1 and RFC 8446 §4.2.3 — rsa_pss_pss_* is not a TLS 1.3
    // signature scheme, so the engine intentionally rejects these PSS-key rows.
    .{
        .name = "rsa_pss_spki_157",
        .root = &fixtures.rsa_pss_spki_cert_der,
        .chain = &.{&fixtures.rsa_pss_spki_cert_der},
        .now_sec = public_now,
        .host_name = "rsa-pss-spki.test",
        .expectation = .tls_rejects,
    },
    .{
        .name = "rsa_pss_spki_salt20_157",
        .root = &fixtures.rsa_pss_spki_salt20_cert_der,
        .chain = &.{&fixtures.rsa_pss_spki_salt20_cert_der},
        .now_sec = public_now,
        .host_name = "rsa-pss-spki-salt20.test",
        .expectation = .tls_rejects,
    },
    .{
        .name = "rsa_pss_unrestricted_157",
        .root = &fixtures.rsa_pss_unrestricted_cert_der,
        .chain = &.{&fixtures.rsa_pss_unrestricted_cert_der},
        .now_sec = 1_795_363_592,
        .host_name = "rsa-pss-unrestricted.test",
        .expectation = .tls_rejects,
    },
};

// RFC 5280 §6 and RFC 8446 §4.4.2 — deterministic valid and negative chains
// must agree, except for individually cited engine-stricter policy rows.
// The anyEKU issuer row is not a differential case: OpenSSL rejects it while
// the engine deliberately follows Go/webpki and accepts it (#155).
test "differential X.509 chain fixtures have zero false accepts" {
    for (&differential_cases) |*case| try expectCase(case);
}

const header_len: u32 = 20;
const max_chain_len: u32 = 5;
const max_arbitrary_der: u32 = 16 * 1024;

fn fuzzPurpose(base: Purpose, control: u8) Purpose {
    if (control & 1 == 0) return base;
    return switch (base) {
        .server => .client,
        .client => .server,
    };
}

fn fuzzHost(base: ?[]const u8, control: u8) ?[]const u8 {
    return switch (control % 3) {
        0 => base,
        1 => "wrong.invalid",
        else => null,
    };
}

fn fuzzNow(base: *const Case, control: u8, offset_bytes: *const [4]u8) i64 {
    const parsed = (Certificate{ .buffer = base.chain[0], .index = 0 }).parse() catch
        return base.now_sec;
    const not_before: i64 = @intCast(parsed.validity.not_before);
    const not_after: i64 = @intCast(parsed.validity.not_after);
    return switch (control % 8) {
        0 => base.now_sec,
        1 => not_before - 1,
        2 => not_before,
        3 => not_before + 1,
        4 => not_after - 1,
        5 => not_after,
        6 => not_after + 1,
        else => math.add(i64, base.now_sec, mem.readInt(i32, offset_bytes, .little)) catch
            base.now_sec,
    };
}

fn fuzzChain(
    base: []const []const u8,
    control: u8,
    unrelated: []const u8,
    storage: *[max_chain_len][]const u8,
) [][]const u8 {
    assert(base.len > 0);
    assert(base.len <= max_chain_len);
    const count: u32 = @intCast(base.len);
    @memcpy(storage[0..count], base[0..count]);
    switch (control % 6) {
        0 => {},
        1 => if (count > 1) return storage[0 .. count - 1],
        2 => if (count < max_chain_len) {
            storage[count] = storage[count - 1];
            return storage[0 .. count + 1];
        },
        3 => if (count > 1) mem.swap([]const u8, &storage[0], &storage[1]),
        4 => mem.reverse([]const u8, storage[0..count]),
        else => if (count < max_chain_len) {
            storage[count] = unrelated;
            return storage[0 .. count + 1];
        },
    }
    return storage[0..count];
}

fn fuzzMutate(
    chain: [][]const u8,
    certificate_control: u8,
    offset_bytes: *const [2]u8,
    mask: u8,
    storage: *[max_arbitrary_der]u8,
) void {
    if (chain.len == 0) return;
    const index = certificate_control % chain.len;
    const der = chain[index];
    if (der.len == 0 or der.len > storage.len) return;
    @memcpy(storage[0..der.len], der);
    const offset = mem.readInt(u16, offset_bytes, .little) % der.len;
    storage[offset] ^= if (mask == 0) 1 else mask;
    chain[index] = storage[0..der.len];
}

fn fuzzDifferential(_: void, input: []const u8) anyerror!void {
    if (input.len < header_len) return;
    const base_index = input[0] % differential_cases.len;
    const base = &differential_cases[base_index];
    const next = &differential_cases[(base_index + 1) % differential_cases.len];
    var chain_storage: [max_chain_len][]const u8 = undefined;
    var chain = fuzzChain(base.chain, input[5], next.chain[0], &chain_storage);
    var mutation_storage: [max_arbitrary_der]u8 = undefined;
    if (input[4] % 4 == 3) {
        const end = @min(input.len, header_len + max_arbitrary_der);
        chain_storage[0] = input[header_len..end];
        chain = chain_storage[0..1];
    } else if (input[4] % 4 != 0) {
        fuzzMutate(chain, input[10], input[11..13], input[13], &mutation_storage);
    }
    const root = if (input[6] & 1 == 0) base.root else next.root;
    const roots = [_][]const u8{root};
    const purpose = fuzzPurpose(base.purpose, input[1]);
    const host_name = fuzzHost(base.host_name, input[2]);
    const now_sec = fuzzNow(base, input[3], input[14..18]);
    const oracle = try opensslVerdict(&roots, chain, now_sec, purpose, host_name);
    const engine = try tlsVerifyChain(&roots, chain, now_sec, purpose, host_name);
    switch (oracle) {
        .accepted => {},
        .rejected => |code| switch (engine) {
            .rejected => {},
            .accepted => {
                if (isInclusiveNotAfterDivergence(&roots, chain, now_sec, code)) return;
                print("fuzz false accept: {s}; OpenSSL error {d}\n", .{ base.name, code });
                print(
                    "controls: purpose={d} host={d} time={d} op={d} chain={d} " ++
                        "root={d} cert={d} mask={d} len={d}\n",
                    .{
                        input[1], input[2],  input[3],  input[4],  input[5],
                        input[6], input[10], input[13], input.len,
                    },
                );
                return error.FalseAccept;
            },
        },
    }
}

// RFC 5280 §6 — Smith mutations select valid chains, reorder/drop/duplicate
// intermediates, swap anchors, cross validity boundaries, mutate DER, and
// supply arbitrary DER. Every libcrypto rejection must remain a rejection.
test "fuzz: differential X.509 chain verification" {
    var storage: [differential_cases.len + 4][header_len + 4]u8 = @splat(@splat(0));
    var corpus: [differential_cases.len + 4][]const u8 = undefined;
    for (&storage, &corpus, 0..) |*seed, *entry, index| {
        seed[0] = @intCast(index % differential_cases.len);
        entry.* = seed;
    }
    // RFC 5280 §4.1 — mutate the Google leaf's outer SEQUENCE tag to SET.
    storage[differential_cases.len][4] = 1;
    storage[differential_cases.len][13] = 1;
    storage[differential_cases.len + 1][4] = 3;
    storage[differential_cases.len + 1][header_len] = 0x30;
    storage[differential_cases.len + 2][5] = 4;
    storage[differential_cases.len + 3][3] = 6;
    try fuzz_compat.fuzzBytes(fuzzDifferential, {}, .{ .corpus = &corpus });
}
