//! Caller-owned ephemeral ECDHE keypairs used by client and server handshakes.
//!
//! TLS 1.3 ClientHello may carry multiple KeyShareEntry values, so this is a
//! small product type rather than a tagged union.

const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const testing = std.testing;

const stdx = @import("stdx");

const ec_kex = @import("ec_kex.zig");
const p256 = ec_kex.p256;
const p384 = ec_kex.p384;
const NamedGroup = @import("kex.zig").NamedGroup;
const x25519 = @import("x25519.zig");

pub const KeyPairs = struct {
    /// Only `secret_key` is meaningful until `derived` contains `.x25519`.
    x25519: x25519.KeyPair,
    /// Only `secret_key` is meaningful until `derived` contains `.p256`.
    p256: p256.KeyPair,
    p384: ?p384.KeyPair,
    /// The public keys that hold their scalar's point. A server can defer
    /// any of them: a deferred key stays all zero until `deriveFor` fills it.
    /// Every byte zero reads as nothing derived, so a wiped keypair cannot
    /// pass for one whose all-zero keys are real. A null `p384` has nothing
    /// to derive and is never inserted.
    derived: std.EnumSet(Public),

    pub const Public = enum { x25519, p256, p384 };
    pub const DeriveError = x25519.Error || p256.Error || p384.Error;

    /// Fallible because generating the P-256 half is: the backend can
    /// refuse, and a refusal it would repeat is the caller's to handle
    /// (shed this handshake), not this function's to hide behind a retry
    /// (#88).
    pub fn init(x25519_keypair: x25519.KeyPair) p256.Error!KeyPairs {
        return .{
            .x25519 = x25519_keypair,
            .p256 = try .generate(),
            .p384 = null,
            // Every key this pair has is eager. `.full` would claim a P-384
            // key that does not exist, and `allPublicKeysDerived` is the
            // question callers actually ask.
            .derived = .init(.{ .x25519 = true, .p256 = true }),
        };
    }

    pub fn initWithP256(
        x25519_keypair: x25519.KeyPair,
        p256_keypair: p256.KeyPair,
    ) KeyPairs {
        return .{
            .x25519 = x25519_keypair,
            .p256 = p256_keypair,
            .p384 = null,
            .derived = .init(.{ .x25519 = true, .p256 = true }),
        };
    }

    /// Server only: defer the P-256 public key. It is a fixed-base scalar
    /// multiplication (plus the backend's key check), wasted on every client
    /// that picks X25519. ServerHandshake derives it when a ClientHello selects
    /// a P-256 group. A client must send its shares up front, so
    /// ClientHandshake rejects deferred keypairs.
    pub fn initDeferredP256(
        x25519_keypair: x25519.KeyPair,
        p256_secret: p256.SecretKey,
    ) KeyPairs {
        return .{
            .x25519 = x25519_keypair,
            .p256 = .{ .secret_key = p256_secret, .public_key = .init(@splat(0)) },
            .p384 = null,
            .derived = .init(.{ .x25519 = true }),
        };
    }

    /// Server only: defer both public keys. The server then pays one
    /// fixed-base multiplication, for the group the ClientHello selects,
    /// instead of one per group (#136). Same client rule as
    /// `initDeferredP256`.
    pub fn initDeferred(x25519_secret: x25519.SecretKey, p256_secret: p256.SecretKey) KeyPairs {
        return .{
            .x25519 = .{ .secret_key = x25519_secret, .public_key = .init(@splat(0)) },
            .p256 = .{ .secret_key = p256_secret, .public_key = .init(@splat(0)) },
            .p384 = null,
            .derived = .empty,
        };
    }

    /// Server only: defer all three public keys, so a server can offer
    /// SecP384r1MLKEM1024 without paying a P-384 fixed-base multiplication on
    /// every connection that selects another group (#247). Same client rule as
    /// the other deferred constructors.
    pub fn initDeferredWithP384(
        x25519_secret: x25519.SecretKey,
        p256_secret: p256.SecretKey,
        p384_secret: p384.SecretKey,
    ) KeyPairs {
        return .{
            .x25519 = .{ .secret_key = x25519_secret, .public_key = .init(@splat(0)) },
            .p256 = .{ .secret_key = p256_secret, .public_key = .init(@splat(0)) },
            .p384 = .{ .secret_key = p384_secret, .public_key = .init(@splat(0)) },
            .derived = .empty,
        };
    }

    /// Attach a P-384 keypair and mark it derived, so `derived` keeps meaning
    /// what it says. Prefer this over assigning `p384` directly.
    pub fn useP384(self: *KeyPairs, keypair: p384.KeyPair) void {
        assert(self.p384 == null);
        self.p384 = keypair;
        self.derived.insert(.p384);
    }

    /// True when every key this pair can put on the wire is derived: both
    /// mandatory classical keys, plus P-384 when one is configured. A null
    /// `p384` has nothing to derive, so it does not count against the answer.
    pub fn allPublicKeysDerived(self: *const KeyPairs) bool {
        if (!self.derived.contains(.x25519) or !self.derived.contains(.p256)) return false;
        return self.p384 == null or self.derived.contains(.p384);
    }

    /// Derive the deferred public key that `group` puts on the wire: its own
    /// for a classical group, its classical component's for a hybrid. No-op
    /// for a key that was never deferred or is derived already.
    pub fn deriveFor(self: *KeyPairs, group: NamedGroup) DeriveError!void {
        const classical = if (group.hybridSpec()) |spec| spec.classical_group else group;
        switch (classical) {
            .x25519 => try self.deriveX25519(),
            .secp256r1 => try self.deriveP256(),
            .secp384r1 => try self.deriveP384(),
            // A group with no ECDHE component has nothing to derive. A new
            // deferrable group needs its own arm here.
            else => {},
        }
    }

    /// Every 32-byte string is a valid X25519 scalar (RFC 7748 §5 clamps
    /// it), so the only failure is the backend's.
    fn deriveX25519(self: *KeyPairs) x25519.Error!void {
        if (self.derived.contains(.x25519)) return;
        var fresh: x25519.KeyPair = try .fromSecret(self.x25519.secret_key);
        defer fresh.secureZero();
        self.x25519.public_key = fresh.public_key;
        self.derived.insert(.x25519);
    }

    /// An invalid caller scalar (`error.IdentityElement`, ~2^-32 of draws)
    /// is replaced by a `p256.KeyPair.generate` draw under its bounded retry
    /// (#88), so a bad scalar costs one OS CSPRNG read, not the handshake.
    /// The bound is one caller scalar plus generate's own
    /// `generate_attempts_max` draws.
    fn deriveP256(self: *KeyPairs) p256.Error!void {
        if (self.derived.contains(.p256)) return;
        var fresh = p256.KeyPair.fromSecret(self.p256.secret_key) catch |err| switch (err) {
            error.IdentityElement => try p256.KeyPair.generate(),
            error.LibcryptoFailed => return err,
        };
        defer fresh.secureZero();
        // A redrawn keypair replaces a rejected caller scalar: wipe it first.
        std.crypto.secureZero(u8, mem.asBytes(&self.p256));
        self.p256 = fresh;
        self.derived.insert(.p256);
    }

    /// A P-384 keypair that was never configured has nothing to derive.
    /// Selection requires the keypair itself (`Server.supportsClassicalGroup`,
    /// `capabilities.requiresP384`), so this only runs on a pair that has one.
    fn deriveP384(self: *KeyPairs) p384.Error!void {
        if (self.derived.contains(.p384)) return;
        const key: *p384.KeyPair = if (self.p384) |*pair| pair else return;
        var fresh = p384.KeyPair.fromSecret(key.secret_key) catch |err| switch (err) {
            error.IdentityElement => try p384.KeyPair.generate(),
            error.LibcryptoFailed => return err,
        };
        defer fresh.secureZero();
        // A redrawn keypair replaces a rejected caller scalar: wipe it first.
        std.crypto.secureZero(u8, mem.asBytes(key));
        key.* = fresh;
        self.derived.insert(.p384);
    }

    pub fn initWithP256P384(
        x25519_keypair: x25519.KeyPair,
        p256_keypair: p256.KeyPair,
        p384_keypair: p384.KeyPair,
    ) KeyPairs {
        return .{
            .x25519 = x25519_keypair,
            .p256 = p256_keypair,
            .p384 = p384_keypair,
            .derived = .full,
        };
    }

    pub fn secureZero(self: *KeyPairs) void {
        // Order matters. Assigning `null` to an optional with a struct payload
        // is free to fill that payload with Debug-mode `undefined` bytes, so
        // clearing the optional after zeroing leaves 0xaa where a P-384 scalar
        // used to be (x86_64 Debug does exactly this; aarch64 did not, which is
        // why it only showed up in CI). Clear first, zero second: a zeroed tag
        // byte is `null`, which the whole-struct zeroing already relies on.
        self.p384 = null;
        std.crypto.secureZero(u8, mem.asBytes(self));
    }
};

// RFC 8446 §4.2.8.2 — the deferred public key is the scalar's SEC1 point,
// the same one the eager constructor computes.
test "deriveFor secp256r1 matches the eager keypair and is idempotent" {
    const seed: p256.SecretKey = .init(@splat(0x42));
    const eager = try p256.KeyPair.fromSecret(seed);
    var kp: KeyPairs = .initDeferredP256(try .generate(), seed);
    defer kp.secureZero();
    try testing.expect(!kp.derived.contains(.p256));
    try kp.deriveFor(.secp256r1);
    try testing.expect(kp.derived.contains(.p256));
    try testing.expectEqualSlices(u8, &eager.public_key.data, &kp.p256.public_key.data);
    try testing.expectEqualSlices(u8, &seed.data, &kp.p256.secret_key.data);
    try kp.deriveFor(.secp256r1);
    try testing.expectEqualSlices(u8, &eager.public_key.data, &kp.p256.public_key.data);
}

// SEC 1 §3.2.1 — the zero scalar is invalid. Deriving redraws instead of
// failing, and the redraw is a consistent keypair.
test "deriveFor secp256r1 replaces an invalid scalar with a fresh draw" {
    var kp: KeyPairs = .initDeferredP256(try .generate(), .init(@splat(0)));
    defer kp.secureZero();
    try kp.deriveFor(.secp256r1);
    try testing.expect(!mem.allEqual(u8, &kp.p256.secret_key.data, 0));
    const check = try p256.KeyPair.fromSecret(kp.p256.secret_key);
    try testing.expectEqualSlices(u8, &check.public_key.data, &kp.p256.public_key.data);
}

// RFC 7748 §6.1 — a deferred X25519 key derives to the scalar's public key.
// RFC 10024 §4 — a hybrid group derives its classical component's key only.
test "deriveFor derives the selected group's key and no other" {
    const Case = struct { group: NamedGroup, derived: std.EnumSet(KeyPairs.Public) };
    const cases = [_]Case{
        .{ .group = .x25519, .derived = .init(.{ .x25519 = true }) },
        .{ .group = .x25519_mlkem768, .derived = .init(.{ .x25519 = true }) },
        .{ .group = .secp256r1, .derived = .init(.{ .p256 = true }) },
        .{ .group = .secp256r1_mlkem768, .derived = .init(.{ .p256 = true }) },
        .{ .group = .secp384r1, .derived = .empty },
        .{ .group = .secp384r1_mlkem1024, .derived = .empty },
    };
    const x25519_seed = stdx.fmt.comptimeHex("77076d0a7318a57d3c16c17251b26645" ++
        "df4c2f87ebc0992ab177fba51db92c2a");
    const x25519_public = stdx.fmt.comptimeHex("8520f0098930a754748b7ddcb43ef75a" ++
        "0dbf3a0d26381af4eba4a98eaa9b4e6a");
    const p256_seed: p256.SecretKey = .init(@splat(0x42));
    const p256_public = (try p256.KeyPair.fromSecret(p256_seed)).public_key.data;
    const zero: [p256.public_length]u8 = @splat(0);
    for (cases) |case| {
        var kp: KeyPairs = .initDeferred(.init(x25519_seed), p256_seed);
        defer kp.secureZero();
        try testing.expect(kp.derived.eql(.empty));
        try kp.deriveFor(case.group);
        try testing.expect(kp.derived.eql(case.derived));
        const x25519_want = if (case.derived.contains(.x25519)) &x25519_public else zero[0..32];
        try testing.expectEqualSlices(u8, x25519_want, &kp.x25519.public_key.data);
        const p256_want = if (case.derived.contains(.p256)) &p256_public else &zero;
        try testing.expectEqualSlices(u8, p256_want, &kp.p256.public_key.data);
        try testing.expectEqualSlices(u8, &x25519_seed, &kp.x25519.secret_key.data);
    }
}

// RFC 8446 §4.2.8.2 — a deferred P-384 key derives the same SEC1 point the
// eager constructor computes, once, and only for a group that uses it (#247).
test "deriveFor secp384r1 matches the eager keypair and is idempotent" {
    const seed: p384.SecretKey = .init(@splat(0x42));
    const eager = try p384.KeyPair.fromSecret(seed);
    var kp: KeyPairs = .initDeferredWithP384(
        .init(@splat(0x11)),
        .init(@splat(0x22)),
        seed,
    );
    defer kp.secureZero();
    try testing.expect(kp.derived.eql(.empty));
    try kp.deriveFor(.secp384r1_mlkem1024);
    try testing.expect(kp.derived.eql(.init(.{ .p384 = true })));
    try testing.expectEqualSlices(u8, &eager.public_key.data, &kp.p384.?.public_key.data);
    try testing.expectEqualSlices(u8, &seed.data, &kp.p384.?.secret_key.data);
    try kp.deriveFor(.secp384r1);
    try testing.expectEqualSlices(u8, &eager.public_key.data, &kp.p384.?.public_key.data);
}

// SEC 1 §3.2.1 — the zero scalar is invalid, and P-384 follows the same
// redraw rule as P-256 (#88).
test "deriveFor secp384r1 replaces an invalid scalar with a fresh draw" {
    var kp: KeyPairs = .initDeferredWithP384(
        .init(@splat(0x11)),
        .init(@splat(0x22)),
        .init(@splat(0)),
    );
    defer kp.secureZero();
    try kp.deriveFor(.secp384r1);
    try testing.expect(!mem.allEqual(u8, &kp.p384.?.secret_key.data, 0));
    const check = try p384.KeyPair.fromSecret(kp.p384.?.secret_key);
    try testing.expectEqualSlices(u8, &check.public_key.data, &kp.p384.?.public_key.data);
}

// RFC 8446 §4.2.8 — a wiped keypair carries no secret, and it reads as
// nothing derived, so its all-zero public keys can never pass as real.
test "secureZero zeroes all secret material" {
    var eager: KeyPairs = .initWithP256P384(try .generate(), try .generate(), try .generate());
    var deferred: KeyPairs = .initDeferred(.init(@splat(0x11)), .init(@splat(0x42)));
    var deferred_p384: KeyPairs = .initDeferredWithP384(
        .init(@splat(0x11)),
        .init(@splat(0x42)),
        .init(@splat(0x43)),
    );
    try deferred.deriveFor(.x25519);
    try deferred_p384.deriveFor(.secp384r1);
    for ([_]*KeyPairs{ &eager, &deferred, &deferred_p384 }) |kp| {
        kp.secureZero();
        try testing.expect(mem.allEqual(u8, mem.asBytes(kp), 0));
        // Every byte zero must also leave the optional readable as null, not
        // as a present-but-zeroed keypair.
        try testing.expect(kp.p384 == null);
        try testing.expect(kp.derived.eql(.empty));
    }
}
