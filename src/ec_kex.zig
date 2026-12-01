//! NIST-curve ephemeral key exchange for TLS 1.3 (secp256r1 and secp384r1).
//!
//! RFC 8446 §4.2.8.2; RFC 8422 §5.1.1
//!
//! The two curves differ in four numbers and in which backend entry point
//! turns a scalar into a point, so they are one implementation and two data
//! rows. They used to be two copied files, and the copy drifted: the P-384
//! draw skipped the wipe of the drawn scalar and never gained the
//! caller-supplied-scalar entry point that P-256 had (#125).
const std = @import("std");
const stdx = @import("stdx");
const assert = std.debug.assert;
const testing = std.testing;

const backend = @import("crypto");
const kex = @import("kex.zig");
const entropy = @import("crypto").entropy;

/// Draws a bounded `generate` may take. A rejected scalar is ~2^-32 of draws
/// on P-256 and ~2^-194 on P-384, so the first draw is nearly always accepted;
/// the bound exists because an unbounded retry is a promise no code can keep
/// (#88).
const generate_attempts_max: u8 = 4;

/// How the backend turns a private scalar into a point or an ECDH key.
pub const ScalarDerivation = enum {
    /// One backend call returns the encoded point (`publicFromSecret`) and
    /// the ECDH key (`ecdhKeyFromSecret`). Both became available on P-256 in
    /// #134; the extra key object the other shape needs is pure overhead.
    direct,
    /// The backend returns a private-key object, which yields the encoded
    /// point and is freed after the ECDH derivation.
    via_key,
};

/// The per-curve data row for `EcCurve`. Everything else — the retry policy,
/// the error contract, the wipe on every exit, and SEC1 point validation —
/// is shared code, so a new curve cannot inherit a stale copy.
pub const Spec = struct {
    /// The TLS 1.3 named group this curve implements (RFC 8446 §4.2.7).
    group: kex.NamedGroup,
    /// The backend's selector for this curve, returned by `toProvider`.
    curve_id: backend.CurveId,
    /// SEC1 uncompressed point length: 0x04 || X || Y.
    public_length: u16,
    /// Scalar length, which is also the DHE shared-secret length.
    secret_length: u16,
    /// The backend namespace holding this curve's primitives.
    curve: type,
    /// How this curve's backend derives a point from a scalar.
    scalar_derivation: ScalarDerivation,
};

/// One NIST curve's ECDHE surface. `p256` and `p384` below are its only
/// instantiations; this body is a declaration list, not logic.
pub fn EcCurve(comptime spec: Spec) type {
    const Curve = spec.curve;

    return struct {
        /// Wire sizes are compile-time constants here, as they were when each
        /// curve had its own file; the data row stores them as fixed-width
        /// integers so a spec cannot name a size that is not one.
        pub const public_length: comptime_int = spec.public_length;
        pub const secret_length: comptime_int = spec.secret_length;

        pub const PublicKey = stdx.mem.Array(public_length);
        pub const SecretKey = stdx.mem.Array(secret_length);

        pub const Error = Curve.Error;

        /// Caller-owned keypair. The public key is SEC1 uncompressed form:
        /// 0x04 || X || Y.
        pub const KeyPair = struct {
            secret_key: SecretKey,
            public_key: PublicKey,

            /// Generate a keypair using the OS CSPRNG; the draw itself still
            /// aborts on CSPRNG failure (see `entropy.fill`). Fallible only
            /// for the backend half — see `generateRetry` for the policy and
            /// `fromSecret` to supply entropy.
            pub fn generate() Error!KeyPair {
                return generateRetry(EntropyAttempt);
            }

            /// Construct a keypair from a caller-supplied raw scalar.
            /// Production callers must supply fresh CSPRNG bytes for each
            /// handshake. An out-of-range scalar returns
            /// `error.IdentityElement`, and the caller can draw again.
            pub fn fromSecret(secret_key: SecretKey) Error!KeyPair {
                return .{
                    .secret_key = secret_key,
                    .public_key = try publicFromSecret(secret_key),
                };
            }

            /// The deterministic entry point is the caller-supplied one: a
            /// test fixture and a handshake must not take different paths.
            pub fn generateDeterministic(seed: SecretKey) Error!KeyPair {
                return fromSecret(seed);
            }

            /// Erase the secret and public key bytes. The keypair is invalid
            /// after this call.
            pub fn secureZero(self: *KeyPair) void {
                std.crypto.secureZero(u8, std.mem.asBytes(self));
            }
        };

        /// The backend curve selector for a named group, for callers that
        /// pass a negotiated group straight through.
        pub fn toProvider(group: kex.NamedGroup) backend.CurveId {
            return switch (group) {
                spec.group => spec.curve_id,
                else => unreachable,
            };
        }

        /// Compute the ECDHE shared secret from our scalar and the peer's
        /// SEC1 uncompressed public point. The result is the field-element
        /// x-coordinate, which TLS 1.3 uses as the DHE input.
        ///
        /// RFC 8446 §7.4.2
        /// The caller owns out. The function clears out on error.
        pub fn sharedSecret(
            secret_key: SecretKey,
            peer_public_key: PublicKey,
            out: *[secret_length]u8,
        ) Error!void {
            errdefer std.crypto.secureZero(u8, out);
            var ours = try ecdhKey(secret_key);
            defer Curve.freeKey(&ours);
            var peer = try Curve.publicKeyFromRaw(&peer_public_key.data);
            defer Curve.freeKey(&peer);

            try Curve.sharedSecretDerive(ours, peer, out);
        }

        /// The draw `generate` actually makes: a CSPRNG scalar, then a
        /// keypair from it.
        const EntropyAttempt = struct {
            fn next() Error!KeyPair {
                var secret_key: [secret_length]u8 = undefined;
                // The drawn scalar is caller-owned scratch (#125): wipe it on
                // every exit, including an invalid draw that the retry
                // discards.
                defer std.crypto.secureZero(u8, &secret_key);
                entropy.fill(&secret_key);
                return KeyPair.fromSecret(.init(secret_key));
            }
        };

        /// The #88 retry policy: retry a bad draw (a scalar outside [1, n-1]),
        /// and propagate a backend failure on its first occurrence.
        fn generateRetry(comptime Attempt: type) Error!KeyPair {
            var attempt: u8 = 1;
            while (true) : (attempt += 1) {
                assert(attempt <= generate_attempts_max);
                return Attempt.next() catch |err| switch (err) {
                    error.IdentityElement => {
                        if (attempt == generate_attempts_max) return err;
                        continue;
                    },
                    error.LibcryptoFailed => return err,
                };
            }
        }

        /// The scalar alone, as an ECDH-capable key object.
        fn ecdhKey(secret_key: SecretKey) Error!Curve.pkey {
            return switch (spec.scalar_derivation) {
                .direct => Curve.ecdhKeyFromSecret(&secret_key.data),
                .via_key => Curve.privateKeyFromSecret(&secret_key.data),
            };
        }

        fn publicFromSecret(secret_key: SecretKey) Error!PublicKey {
            return switch (spec.scalar_derivation) {
                .direct => .init(try Curve.publicFromSecret(&secret_key.data)),
                .via_key => via_key: {
                    var key = try Curve.privateKeyFromSecret(&secret_key.data);
                    defer Curve.freeKey(&key);
                    break :via_key .init(try Curve.rawPublicKeyFromPrivate(key));
                },
            };
        }
    };
}

pub const p256 = EcCurve(.{
    .group = .secp256r1,
    .curve_id = .p256,
    .public_length = 65,
    .secret_length = 32,
    .curve = backend.p256,
    .scalar_derivation = .direct,
});

pub const p384 = EcCurve(.{
    .group = .secp384r1,
    .curve_id = .p384,
    .public_length = 97,
    .secret_length = 48,
    .curve = backend.p384,
    .scalar_derivation = .via_key,
});

const p256_seed_a = stdx.fmt.comptimeHex("000102030405060708090a0b0c0d0e0f" ++
    "101112131415161718191a1b1c1d1e1f");
const p256_seed_b = stdx.fmt.comptimeHex("202122232425262728292a2b2c2d2e2f" ++
    "303132333435363738393a3b3c3d3e3f");
const p384_seed_a = stdx.fmt.comptimeHex("000102030405060708090a0b0c0d0e0f" ++
    "101112131415161718191a1b1c1d1e1f" ++
    "202122232425262728292a2b2c2d2e2f");
const p384_seed_b = stdx.fmt.comptimeHex("303132333435363738393a3b3c3d3e3f" ++
    "404142434445464748494a4b4c4d4e4f" ++
    "505152535455565758595a5b5c5d5e5f");

/// SEC 1 §3.2.1 — a rejected scalar tells the caller to draw again, and the
/// first accepted scalar wins.
fn expectCallerRetriesRejectedScalar(
    comptime Curve: type,
    accepted: Curve.SecretKey,
) !void {
    const candidates = [_]Curve.SecretKey{
        .init(@splat(0)),
        accepted,
    };
    var attempts: u32 = 0;
    var keypair: ?Curve.KeyPair = null;
    for (candidates) |candidate| {
        attempts += 1;
        keypair = Curve.KeyPair.fromSecret(candidate) catch |err| switch (err) {
            error.IdentityElement => continue,
            error.LibcryptoFailed => return err,
        };
        break;
    }

    try testing.expect(keypair != null);
    try testing.expectEqual(@as(u32, 2), attempts);
    try testing.expectEqual(@as(u8, 0x04), keypair.?.public_key.data[0]);
}

/// RFC 8446 §7.4.2 — two deterministic keypairs agree on the shared secret.
fn expectPeersAgree(
    comptime Curve: type,
    seed_a: Curve.SecretKey,
    seed_b: Curve.SecretKey,
) !void {
    const alice = try Curve.KeyPair.generateDeterministic(seed_a);
    const bob = try Curve.KeyPair.generateDeterministic(seed_b);

    var alice_secret: [Curve.secret_length]u8 = undefined;
    defer std.crypto.secureZero(u8, &alice_secret);
    var bob_secret: [Curve.secret_length]u8 = undefined;
    defer std.crypto.secureZero(u8, &bob_secret);
    try Curve.sharedSecret(alice.secret_key, bob.public_key, &alice_secret);
    try Curve.sharedSecret(bob.secret_key, alice.public_key, &bob_secret);
    try testing.expectEqualSlices(u8, &alice_secret, &bob_secret);
}

/// Healthy-backend smoke: the real entropy path only. Under a healthy backend
/// this passes with or without the #88 bug — the policy claims are pinned by
/// the `generateRetry` tests, not here.
fn expectHealthyEntropyPath(comptime Curve: type) !void {
    var keypair = try Curve.KeyPair.generate();
    defer keypair.secureZero();
    try testing.expectEqual(@as(u8, 0x04), keypair.public_key.data[0]);
    // Two calls draw independently; identical secrets would indict the
    // entropy source, not the loop.
    var second = try Curve.KeyPair.generate();
    defer second.secureZero();
    try testing.expect(!std.mem.eql(
        u8,
        &keypair.secret_key.data,
        &second.secret_key.data,
    ));
}

fn expectSecureZeroErases(comptime Curve: type, seed: Curve.SecretKey) !void {
    var keypair = try Curve.KeyPair.generateDeterministic(seed);
    try testing.expect(!std.mem.allEqual(u8, std.mem.asBytes(&keypair), 0));
    keypair.secureZero();
    try testing.expect(std.mem.allEqual(u8, std.mem.asBytes(&keypair), 0));
}

// #88 — a terminal backend failure surfaces after exactly one attempt. The
// tripwire seed makes a regressed retry fail the assertion, not hang.
fn expectRetryStopsOnBackendFailure(comptime Curve: type) !void {
    const Draw = struct {
        var calls: u32 = 0;
        fn next() Curve.Error!Curve.KeyPair {
            calls += 1;
            if (calls == 1) return error.LibcryptoFailed;
            return Curve.KeyPair.generateDeterministic(.init(@splat(0x42)));
        }
    };
    Draw.calls = 0;
    try testing.expectError(error.LibcryptoFailed, Curve.generateRetry(Draw));
    try testing.expectEqual(@as(u32, 1), Draw.calls);
}

// #88 — an invalid scalar retries exactly to the bound, no further. The
// tripwire seed makes an unbounded regression fail the assertion, not hang.
fn expectRetryStopsAtBound(comptime Curve: type) !void {
    const Draw = struct {
        var calls: u32 = 0;
        fn next() Curve.Error!Curve.KeyPair {
            calls += 1;
            if (calls <= generate_attempts_max) {
                return Curve.KeyPair.generateDeterministic(.init(@splat(0)));
            }
            return Curve.KeyPair.generateDeterministic(.init(@splat(0x42)));
        }
    };
    Draw.calls = 0;
    try testing.expectError(error.IdentityElement, Curve.generateRetry(Draw));
    try testing.expectEqual(@as(u32, generate_attempts_max), Draw.calls);
}

// #88 — one bad draw then a good one succeeds on the second attempt.
fn expectRetryRecovers(comptime Curve: type) !void {
    const Draw = struct {
        var calls: u32 = 0;
        fn next() Curve.Error!Curve.KeyPair {
            calls += 1;
            const seed: Curve.SecretKey = if (calls == 1)
                .init(@splat(0))
            else
                .init(@splat(0x42));
            return Curve.KeyPair.generateDeterministic(seed);
        }
    };
    Draw.calls = 0;
    const keypair = try Curve.generateRetry(Draw);
    try testing.expectEqual(@as(u8, 0x04), keypair.public_key.data[0]);
    try testing.expectEqual(@as(u32, 2), Draw.calls);
}

/// SEC 1 §3.2.1 — the scalar must lie in [1, n-1]; the backend range-checks
/// it against the group order before any point math (#88).
fn expectScalarRange(comptime Curve: type, order: Curve.SecretKey) !void {
    // zero: below the range.
    try testing.expectError(
        error.IdentityElement,
        Curve.KeyPair.fromSecret(.init(@splat(0))),
    );
    // n: the first scalar above the range.
    try testing.expectError(
        error.IdentityElement,
        Curve.KeyPair.fromSecret(order),
    );
    // All ones: far above the range, still one scalar of this width.
    try testing.expectError(
        error.IdentityElement,
        Curve.KeyPair.fromSecret(.init(@splat(0xff))),
    );
    // n - 1: the largest valid scalar, so the upper bound is inclusive-exact.
    var order_minus_1 = order;
    order_minus_1.data[order.data.len - 1] -= 1; // n ends in an odd byte.
    const keypair = try Curve.KeyPair.fromSecret(order_minus_1);
    try testing.expectEqual(@as(u8, 0x04), keypair.public_key.data[0]);
    try testing.expectEqual(
        @as(usize, Curve.public_length),
        keypair.public_key.data.len,
    );
    // The two entry points are one code path; assert they agree so a later
    // split cannot reintroduce a divergent derivation.
    const deterministic = try Curve.KeyPair.generateDeterministic(order_minus_1);
    try testing.expectEqualSlices(
        u8,
        &keypair.public_key.data,
        &deterministic.public_key.data,
    );
}

/// RFC 8446 §4.2.8.2 — peers must reject malformed public keys for the group.
fn expectCompressedPointRejected(
    comptime Curve: type,
    seed: Curve.SecretKey,
) !void {
    const alice = try Curve.KeyPair.generateDeterministic(seed);
    var compressed: [Curve.public_length]u8 = @splat(0);
    compressed[0] = 0x02;
    var out: [Curve.secret_length]u8 = @splat(0xa5);
    try testing.expectError(
        error.IdentityElement,
        Curve.sharedSecret(alice.secret_key, .init(compressed), &out),
    );
    try testing.expect(std.mem.allEqual(u8, &out, 0));
}

// RFC 8448 §5 — the fixed P-256 scalar derives the documented SEC1 public key.
test "p256: KeyPair.fromSecret derives the RFC 8448 public key" {
    const secret: p256.SecretKey = .init(stdx.fmt.comptimeHex(
        "ab5473467e19346ceb0a0414e41da21d" ++
            "4d2445bc3025afe97c4e8dc8d513da39",
    ));
    const expected = stdx.fmt.comptimeHex(
        "04a6da7392ec591e17abfd535964b99894d13befb221b3def2ebe3830eac8f0151" ++
            "812677c4d6d2237e85cf01d6910cfb83954e76ba7352830534159897e8065780",
    );
    const keypair = try p256.KeyPair.fromSecret(secret);
    try testing.expectEqualSlices(u8, &expected, &keypair.public_key.data);
}

// SEC 1 §3.2.1 / RFC 8446 §4.2.8.2 — P-384 key shares are uncompressed SEC1
// points, so the encoding is 97 bytes starting with 0x04.
test "p384: generateDeterministic emits an uncompressed SEC1 key" {
    var keypair = try p384.KeyPair.generateDeterministic(.init(p384_seed_a));
    defer keypair.secureZero();
    try testing.expectEqual(@as(u8, 0x04), keypair.public_key.data[0]);
    try testing.expectEqual(@as(usize, 97), keypair.public_key.data.len);
}

// SEC 1 §3.2.1 — P-384 gained `fromSecret` with this unification, so both
// curves now carry the same caller-side retry contract (#125).
test "p256: fromSecret caller retries a rejected scalar" {
    try expectCallerRetriesRejectedScalar(p256, .init(p256_seed_a));
}

test "p384: fromSecret caller retries a rejected scalar" {
    try expectCallerRetriesRejectedScalar(p384, .init(p384_seed_a));
}

test "p256: sharedSecret deterministic peers agree" {
    try expectPeersAgree(p256, .init(p256_seed_a), .init(p256_seed_b));
}

test "p384: sharedSecret deterministic peers agree" {
    try expectPeersAgree(p384, .init(p384_seed_a), .init(p384_seed_b));
}

test "p256: KeyPair.generate healthy entropy path" {
    try expectHealthyEntropyPath(p256);
}

test "p384: KeyPair.generate healthy entropy path" {
    try expectHealthyEntropyPath(p384);
}

test "p256: KeyPair.secureZero erases secret and public material" {
    try expectSecureZeroErases(p256, .init(p256_seed_a));
}

test "p384: KeyPair.secureZero erases secret and public material" {
    try expectSecureZeroErases(p384, .init(p384_seed_a));
}

test "p256: generateRetry terminal LibcryptoFailed is not retried" {
    try expectRetryStopsOnBackendFailure(p256);
}

test "p384: generateRetry terminal LibcryptoFailed is not retried" {
    try expectRetryStopsOnBackendFailure(p384);
}

test "p256: generateRetry invalid scalar retries exactly to the bound" {
    try expectRetryStopsAtBound(p256);
}

test "p384: generateRetry invalid scalar retries exactly to the bound" {
    try expectRetryStopsAtBound(p384);
}

test "p256: generateRetry retries a bad draw and succeeds" {
    try expectRetryRecovers(p256);
}

test "p384: generateRetry retries a bad draw and succeeds" {
    try expectRetryRecovers(p384);
}

test "p256: KeyPair scalar range [1, n-1]" {
    // n, the P-256 base-point order (SEC 2, "secp256r1").
    const order: p256.SecretKey = .init(stdx.fmt.comptimeHex(
        "ffffffff00000000ffffffffffffffff" ++
            "bce6faada7179e84f3b9cac2fc632551",
    ));
    try expectScalarRange(p256, order);
}

test "p384: KeyPair scalar range [1, n-1]" {
    // n, the P-384 base-point order (SEC 2, "secp384r1").
    const order: p384.SecretKey = .init(stdx.fmt.comptimeHex(
        "ffffffffffffffffffffffffffffffff" ++
            "ffffffffffffffff" ++
            "c7634d81f4372ddf581a0db248b0a77aecec196accc52973",
    ));
    try expectScalarRange(p384, order);
}

test "p256: sharedSecret rejects a compressed point" {
    try expectCompressedPointRejected(p256, .init(p256_seed_a));
}

test "p384: sharedSecret rejects a compressed point" {
    try expectCompressedPointRejected(p384, .init(p384_seed_a));
}

comptime {
    assert(@sizeOf(p256.PublicKey) == p256.public_length);
    assert(@sizeOf(p256.SecretKey) == p256.secret_length);
    assert(@sizeOf(p384.PublicKey) == p384.public_length);
    assert(@sizeOf(p384.SecretKey) == p384.secret_length);
}
