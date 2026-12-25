const std = @import("std");

const CryptoBackend = enum { auto, native, openssl, @"aws-lc", boringssl };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const crypto_backend = b.option(
        CryptoBackend,
        "crypto",
        "Crypto backend: native (default), auto, openssl, aws-lc, or boringssl",
    ) orelse .native;
    const crypto_approved_only = b.option(
        bool,
        "crypto-approved-only",
        "Narrow an explicit or auto-detected libcrypto backend to its approved-algorithm policy",
    ) orelse false;
    const tls_dep = b.dependency("tls", .{
        .target = target,
        .optimize = optimize,
        .crypto = crypto_backend,
        .@"crypto-approved-only" = crypto_approved_only,
    });
    const mod = b.addModule("tls_nonblocking", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "tls", .module = tls_dep.module("tls") }},
    });
    if (b.pkg_hash.len != 0) return;

    const footprint = b.addExecutable(.{
        .name = "tls-nonblocking-footprint",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/footprint.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "tls_nonblocking", .module = mod }},
        }),
    });
    const report = b.addRunArtifact(footprint);
    report.has_side_effects = true;
    b.step("footprint", "Report per-slot TLS storage for this target").dependOn(&report.step);

    const testingx = b.dependencyLazy("testingx", .{ .target = target }) catch return;
    const fixtures = b.createModule(.{
        .root_source_file = tls_dep.path("tests/fixtures/fixtures.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "testingx", .module = testingx.module("testingx") }},
    });
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "tls_nonblocking", .module = mod },
                .{ .name = "tls", .module = tls_dep.module("tls") },
                .{ .name = "fixtures", .module = fixtures },
            },
        }),
        .test_runner = .{ .path = testingx.path("src/runner.zig"), .mode = .simple },
    });
    const run = b.addRunArtifact(tests);
    run.has_side_effects = true;
    const unit_tests = b.addTest(.{
        .root_module = mod,
        .test_runner = .{ .path = testingx.path("src/runner.zig"), .mode = .simple },
    });
    const run_units = b.addRunArtifact(unit_tests);
    run_units.has_side_effects = true;
    // The unit tests link libc, which hid the `std.os.environ` compile error
    // in `anchors.loadSystem` on a native no-libc Linux consumer. Compile a
    // tiny consumer that references the loader without libc.
    const nolibc_mod = b.createModule(.{
        .root_source_file = b.path("src/nolibc_compile_check.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "tls_nonblocking", .module = mod }},
    });
    const nolibc_check = b.addExecutable(.{
        .name = "tls-nonblocking-nolibc-check",
        .root_module = nolibc_mod,
    });
    const nolibc_step = b.step(
        "nolibc-check",
        "Compile the anchors OS trust-store loader without libc",
    );
    nolibc_step.dependOn(&nolibc_check.step);

    const test_step = b.step("test", "Run byte-stream and backpressure tests");
    test_step.dependOn(&run.step);
    test_step.dependOn(&run_units.step);
    if (crypto_backend == .native) test_step.dependOn(&nolibc_check.step);
}
