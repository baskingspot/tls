//! Gate for `tests/fixtures/openssl_replay.txtar`.
//!
//! The archive is a byte-exact OpenSSL server transcript recorded against this
//! engine's classical ClientHello with fixed client secrets. Nothing else in
//! CI reads it, so without this test a capture regenerated with the default
//! post-quantum policy would break `just bench` and nothing else.

const std = @import("std");
const print = std.debug.print;
const testing = std.testing;

const replay_fixture = @import("../bench/replay_fixture.zig");

// RFC 8448-class replay: the capture must still authenticate and complete.
test "openssl replay: every captured suite completes the handshake" {
    // The committed archive was recorded against a libcrypto (openssl)
    // ClientHello, whose `signature_algorithms` list is the provider row. A
    // backend with a different list (native adds rsa_pss_rsae_sha512) cannot
    // replay it: Finished verification fails for a reason that is about
    // provenance, not the engine. Regenerate with
    // `-Dcrypto=openssl`, as `replay_inputs.zig` documents.
    if (!replay_fixture.captureMatchesBackend()) return error.SkipZigTest;

    var records_buf: [2048]u8 = undefined;
    var out: [1024]u8 = undefined;
    // `inline for` because the archive decodes at comptime: the section name
    // has to be a comptime value.
    inline for (replay_fixture.suites) |name| {
        const records = try replay_fixture.section(name, &records_buf);
        replay_fixture.replayHandshake(records, &out) catch |err| {
            print("replay fixture {s} failed: {t}\n", .{ name, err });
            return err;
        };
    }
}
