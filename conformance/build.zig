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

    // The C ABI client (#256) links the published libbaskingspot_tls.a, so the
    // dependency builds it. -Dcapi refuses the native backend by contract, so
    // it is requested only where a libcrypto family is in play.
    const capi = crypto_backend != .native;
    const tls_dep = b.dependency("tls", .{
        .target = target,
        .optimize = optimize,
        .crypto = crypto_backend,
        .@"crypto-approved-only" = crypto_approved_only,
        .capi = capi,
    });
    const tls_mod = tls_dep.module("tls");

    // Shared networking helpers — same module as the examples.

    // Test fixtures module — same module as the root build. It imports
    // testingx for the comptime txtar decoders, so this build declares the
    // same lazy dependency. Lazy: only fetched when this build runs.
    const testingx_dep: ?*std.Build.Dependency = b.dependencyLazy("testingx", .{
        .target = target,
    }) catch null;
    const fixtures_mod = b.createModule(.{
        .root_source_file = b.path("../tests/fixtures/fixtures.zig"),
        .target = target,
        .optimize = optimize,
    });
    if (testingx_dep) |t| fixtures_mod.addImport("testingx", t.module("testingx"));

    {
        const dep = b.dependency("tlsanvil", .{});
        const jar = dep.path("TLS-Anvil.jar");
        const install_jar = b.addInstallFile(jar, "tools/TLS-Anvil.jar");
        // TLS-Anvil's manifest references adjacent lib/*.jar entries; install
        // them with the main jar so `java -jar zig-out/tools/TLS-Anvil.jar`
        // reaches the CLI instead of failing during class loading.
        const install_lib = b.addInstallDirectory(.{
            .source_dir = dep.path("lib"),
            .install_dir = .{ .custom = "tools" },
            .install_subdir = "lib",
        });
        b.getInstallStep().dependOn(&install_jar.step);
        b.getInstallStep().dependOn(&install_lib.step);
        // #91: repair missing CA constraints and DateTime serialization in
        // the installed fixture jars, leaving the pinned dependencies intact.
        const patch_chain_provider = b.addSystemCommand(&.{
            "bash",
        });
        patch_chain_provider.addFileArg(b.path("scripts/anvil-chain-provider-patch/apply.sh"));
        // Zig 0.17 removed Build.getInstallPath: the install prefix is a
        // lazy path resolved in the make phase, which is when this step runs.
        if (comptime @hasDecl(std.Build, "getInstallPath")) {
            patch_chain_provider.addArg(b.getInstallPath(.{ .custom = "tools" }, "lib"));
        } else {
            patch_chain_provider.addFileArg(.{
                .relative = .{ .base = .install_prefix, .sub_path = "tools/lib" },
            });
        }
        patch_chain_provider.step.dependOn(&install_jar.step);
        patch_chain_provider.step.dependOn(&install_lib.step);
        b.getInstallStep().dependOn(&patch_chain_provider.step);
    }

    inline for (.{
        .{ .name = "tlsfuzzer_server", .src = "src/tlsfuzzer_server.zig" },
        .{ .name = "anvil_client", .src = "src/anvil_client.zig" },
    }) |entry| {
        const exe_mod = b.createModule(.{
            .root_source_file = b.path(entry.src),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "tls", .module = tls_mod }},
        });
        exe_mod.addImport("fixtures", fixtures_mod);
        exe_mod.link_libc = true;
        const exe = b.addExecutable(.{
            .name = entry.name,
            .root_module = exe_mod,
        });
        b.installArtifact(exe);
    }

    // The C ABI client (#256): a TLS-Anvil trigger that sees only
    // include/baskingspot_tls.h and libbaskingspot_tls.a. The Zig harnesses
    // above import the engine's module directly, so they cannot observe an
    // extern struct, callconv(.c), or flattened-event mistake.
    if (capi) {
        const tls_build = b.lazyImport(@This(), "tls") orelse
            @panic("tls must be a lazy-importable dependency");
        const libs = switch (crypto_backend) {
            .auto => tls_build.cryptoLibs(b),
            .openssl => tls_build.cryptoLibsFor(b, .openssl),
            .@"aws-lc" => tls_build.cryptoLibsFor(b, .@"aws-lc"),
            .boringssl => tls_build.cryptoLibsFor(b, .boringssl),
            .native => unreachable,
        };
        const c_client_mod = b.createModule(.{
            .root_source_file = null,
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        c_client_mod.addCSourceFile(.{
            .file = b.path("src/anvil_client_c.c"),
            .flags = &.{},
        });
        c_client_mod.addIncludePath(tls_dep.path("include"));
        c_client_mod.linkLibrary(tls_dep.artifact("baskingspot_tls"));
        // The consumer names the same libcrypto the library was built against;
        // pkg-config supplies both the include path and the -L.
        c_client_mod.linkSystemLibrary(libs.crypto, .{});
        c_client_mod.linkSystemLibrary("m", .{});
        const c_client = b.addExecutable(.{
            .name = "anvil_client_c",
            .root_module = c_client_mod,
        });
        b.installArtifact(c_client);
    }

    // Harness unit tests (#91 diagnostics probe: record reconstruction and
    // source-port lookup). Run with `zig build test` inside conformance/.
    const test_step = b.step("test", "Run conformance harness unit tests");
    {
        const mod = b.createModule(.{
            .root_source_file = b.path("src/anvil_client.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "tls", .module = tls_mod }},
        });
        mod.addImport("fixtures", fixtures_mod);
        mod.link_libc = true;
        const unit_tests = b.addTest(.{ .root_module = mod });
        const run_tests = b.addRunArtifact(unit_tests);
        run_tests.has_side_effects = true;
        test_step.dependOn(&run_tests.step);
    }
}
