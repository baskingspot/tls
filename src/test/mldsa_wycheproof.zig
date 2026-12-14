//! Wycheproof ML-DSA verification vectors (#250). Unmodified upstream JSON is
//! embedded at compile time; every case calls `crypto.mldsa.verify`.

const std = @import("std");
const print = std.debug.print;
const mem = std.mem;
const testing = std.testing;

const mldsa = @import("crypto").mldsa;
const fixtures = @import("fixtures");

const VectorFile = struct {
    algorithm: []const u8,
    numberOfTests: u32,
    testGroups: []const TestGroup,
};
const TestGroup = struct { publicKey: []const u8, tests: []const TestCase };
const TestCase = struct {
    tcId: u32,
    comment: []const u8 = "",
    msg: []const u8,
    sig: []const u8,
    result: []const u8,
    ctx: ?[]const u8 = null,
};

fn reject(
    comptime name: []const u8,
    case: TestCase,
    expected: []const u8,
    failure: ?anyerror,
) error{TestUnexpectedResult} {
    print(
        "Wycheproof {s}: tcId {d} ({s}) expected {s}, got {t}\n",
        .{ name, case.tcId, case.comment, expected, failure orelse error.Accepted },
    );
    return error.TestUnexpectedResult;
}

const Expect = struct { valid: u32, invalid: u32 };

fn run(
    comptime set: mldsa.ParameterSet,
    comptime name: []const u8,
    comptime algorithm: []const u8,
    json: []const u8,
    expected_cases: u32,
    expect: Expect,
) !void {
    const parsed = try std.json.parseFromSlice(VectorFile, testing.allocator, json, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_if_needed,
    });
    defer parsed.deinit();

    // The pinned algorithm name guards against a file swap.
    try testing.expectEqualStrings(algorithm, parsed.value.algorithm);
    // No escapes, so .alloc_if_needed borrows the hex from `json`; check every
    // group key, not just the first, so a copying parser would fail.
    for (parsed.value.testGroups) |group| {
        try testing.expect(@intFromPtr(group.publicKey.ptr) >= @intFromPtr(json.ptr) and
            @intFromPtr(group.publicKey.ptr) + group.publicKey.len <=
                @intFromPtr(json.ptr) + json.len);
    }
    var case_count: u32 = 0;
    var valid: u32 = 0;
    var context_valid: u32 = 0;
    var invalid: u32 = 0;
    var invalid_ctx: u32 = 0;
    var acceptable: u32 = 0;
    var invalid_encoding: u32 = 0;
    var signature_failed: u32 = 0;

    for (parsed.value.testGroups) |group| {
        var pk_buf: [mldsa.ParameterSet.max_public_key_len + 1]u8 = undefined;
        const pk = try std.fmt.hexToBytes(&pk_buf, group.publicKey);
        for (group.tests) |case| {
            case_count += 1;
            var msg_buf: [64]u8 = undefined;
            var sig_buf: [mldsa.ParameterSet.max_signature_len + 1]u8 = undefined;
            const msg = try std.fmt.hexToBytes(&msg_buf, case.msg);
            const sig = try std.fmt.hexToBytes(&sig_buf, case.sig);
            var failure: ?anyerror = null;
            mldsa.verify(set, pk, msg, sig) catch |err| {
                failure = err;
            };
            const has_context = if (case.ctx) |ctx| ctx.len != 0 else false;

            if (mem.eql(u8, case.result, "valid")) {
                if (has_context) {
                    // draft-ietf-tls-mldsa-06 §3.2: ctx is empty here.
                    context_valid += 1;
                    const got = failure orelse
                        return reject(name, case, "SignatureVerificationFailed", null);
                    if (got != error.SignatureVerificationFailed)
                        return reject(name, case, "SignatureVerificationFailed", got);
                    continue;
                }
                valid += 1;
                if (failure) |err| return reject(name, case, "accept", err);
            } else if (mem.eql(u8, case.result, "invalid")) {
                // Outside the empty-context domain: either verdict is fine.
                if (has_context) {
                    invalid_ctx += 1;
                    continue;
                }
                invalid += 1;
                const err = failure orelse return reject(name, case, "reject", null);
                const expected = "InvalidEncoding or SignatureVerificationFailed";
                switch (err) {
                    error.InvalidEncoding => invalid_encoding += 1,
                    error.SignatureVerificationFailed => signature_failed += 1,
                    else => return reject(name, case, expected, err),
                }
            } else if (mem.eql(u8, case.result, "acceptable")) {
                acceptable += 1;
            } else return reject(name, case, "valid/invalid/acceptable", failure);
        }
    }

    try testing.expectEqual(parsed.value.numberOfTests, case_count);
    try testing.expectEqual(expected_cases, case_count);
    try testing.expectEqual(valid + context_valid + invalid + invalid_ctx + acceptable, case_count);
    try testing.expectEqual(@as(u32, 2), context_valid);
    try testing.expectEqual(@as(u32, 5), invalid_ctx);
    try testing.expectEqual(@as(u32, 0), acceptable);
    try testing.expectEqual(expect.valid, valid);
    try testing.expectEqual(expect.invalid, invalid);
    try testing.expectEqual(invalid, invalid_encoding + signature_failed);
}

// FIPS 204 §3.6.2, Algorithm 3 — full Wycheproof v1 ML-DSA verify sets.
test "Wycheproof ML-DSA-44: 180 verification vectors" {
    try run(
        .mldsa44,
        "mldsa_44_verify_test.json",
        "ML-DSA-44",
        fixtures.wycheproof_mldsa44_verify,
        180,
        .{ .valid = 75, .invalid = 98 },
    );
}

test "Wycheproof ML-DSA-65: 210 verification vectors" {
    try run(
        .mldsa65,
        "mldsa_65_verify_test.json",
        "ML-DSA-65",
        fixtures.wycheproof_mldsa65_verify,
        210,
        .{ .valid = 77, .invalid = 126 },
    );
}

test "Wycheproof ML-DSA-87: 241 verification vectors" {
    try run(
        .mldsa87,
        "mldsa_87_verify_test.json",
        "ML-DSA-87",
        fixtures.wycheproof_mldsa87_verify,
        241,
        .{ .valid = 69, .invalid = 165 },
    );
}
