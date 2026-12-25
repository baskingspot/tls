const std = @import("std");
const Build = std.Build;
const panic = std.debug.panic;

const zon = @import("build.zig.zon");

const bench_mod = @import("src/build/bench.zig");
const crypto_libs = @import("src/build/crypto_libs.zig");
const examples_mod = @import("src/build/examples.zig");
const tests = @import("src/build/tests.zig");
const translate_c = @import("src/build/translate_c.zig");

const CryptoBackend = enum { auto, native, openssl, @"aws-lc", boringssl };

/// The libcrypto-family pkg-config modules this build resolved (#223):
/// `libcrypto`/`libssl` when the package answers to OpenSSL's names,
/// `libcrypto-awslc`/`libssl-awslc` when it suffixes them, and the bare library
/// name when no pkg-config file exists either way.
///
/// A consumer that compiles its own C API against the same libcrypto reaches
/// this through the dependency's build.zig, so both builds name one library:
///
///     const tls_build = b.lazyImport(@This(), "tls") orelse @panic("tls is lazy");
///     const libs = tls_build.cryptoLibs(b);
///     module.linkSystemLibrary(libs.crypto, .{});
///
/// `b` is the caller's build, so the probe reads the caller's pkg-config path.
pub fn cryptoLibs(b: *Build) crypto_libs.Libraries {
    return crypto_libs.resolve(b);
}

/// The same resolution pinned to one backend. A consumer whose C module links
/// libcrypto itself uses this when its pkg-config path carries more than one
/// family: an aws-lc build gets `libcrypto-awslc` even when OpenSSL's
/// `libcrypto.pc` is also present.
pub fn cryptoLibsFor(b: *Build, backend: crypto_libs.Backend) crypto_libs.Libraries {
    return crypto_libs.resolveFor(b, backend);
}

/// The default target must be the host (#229). Zig's aarch64 Linux CPU
/// detection uses the host's system registers; an explicit CPU model in
/// `default_target` drops every feature the model lacks and can emit
/// instructions the host does not implement. `-Dtarget` and `-Dcpu` stay the
/// caller's choice.
fn assertNativeTarget(b: *Build, target: Build.ResolvedTarget) void {
    const user_selected = b.user_input_options.get("target") != null or
        b.user_input_options.get("cpu") != null or
        b.user_input_options.get("ofmt") != null or
        b.user_input_options.get("dynamic-linker") != null;
    if (!user_selected and !target.query.isNative()) {
        panic(
            "default build target is not native ({s}); pass -Dtarget/-Dcpu " ++
                "explicitly to cross-compile",
            .{target.result.cpu.model.name},
        );
    }
}

pub fn build(b: *Build) void {
    const target = b.standardTargetOptions(.{});
    assertNativeTarget(b, target);
    const optimize = b.standardOptimizeOption(.{});
    const crypto_backend = b.option(
        CryptoBackend,
        "crypto",
        "Crypto backend: native (default), auto, openssl, aws-lc, or boringssl; " ++
            "auto detects the libcrypto headers",
    ) orelse .native;
    const native_crypto = crypto_backend == .native;
    const crypto_approved_only = b.option(
        bool,
        "crypto-approved-only",
        "Negotiate only approved algorithms: AES-GCM cipher suites, P-256/P-384 " ++
            "groups, and the corresponding signature schemes. This is an " ++
            "algorithm policy, not a FIPS 140-3 validation claim.",
    ) orelse false;
    // Fuzz mode uses the default test runner, which speaks the server protocol
    // that `zig build test --fuzz` needs; `-Dfuzz=true` selects it. testingx's
    // `.mode = .simple` bypasses that protocol, so it is only used for normal
    // (non-fuzz) test runs.
    const fuzz_mode =
        b.option(bool, "fuzz", "Enable fuzzing (uses the default test runner)") orelse false;
    // Native differential oracle: link libcrypto only into a separate test
    // target so the native library and main test binary stay libcrypto-free.
    const native_oracle = b.option(
        bool,
        "native-oracle",
        "Build the native differential X.509 test target with a libcrypto oracle",
    ) orelse false;

    const build_options = b.addOptions();
    build_options.addOption(CryptoBackend, "crypto", crypto_backend);
    build_options.addOption(bool, "crypto_approved_only", crypto_approved_only);
    build_options.addOption([:0]const u8, "version", zon.version);

    // The C ABI is built against system libcrypto headers by contract (#199).
    // Reject the native combination instead of silently omitting the artifact.
    const capi = b.option(
        bool,
        "capi",
        "Build the C ABI library (libbaskingspot_tls.a)",
    ) orelse false;
    if (native_crypto and capi) panic("-Dcapi requires a libcrypto -Dcrypto backend", .{});

    // #223 — resolve the libcrypto family through pkg-config once: the aws-lc
    // packaging may name the modules `libcrypto-awslc`/`libssl-awslc`. The
    // native backend links no libcrypto, so it resolves nothing.
    const libs_backend: crypto_libs.Backend = switch (crypto_backend) {
        .auto => .auto,
        .native => .auto, // unused: native links no libcrypto.
        .openssl => .openssl,
        .@"aws-lc" => .@"aws-lc",
        .boringssl => .boringssl,
    };
    const c_libs: ?crypto_libs.Libraries = if (native_crypto)
        null
    else
        crypto_libs.resolveFor(b, libs_backend);

    // Fixed-capacity containers and memory scans. A production dependency:
    // the library imports it, so it is resolved before the consumer early
    // return.
    const stdx_dep = b.dependency("stdx", .{
        .target = target,
        .optimize = optimize,
    });
    const crypto_dep = b.dependency("crypto", .{
        .target = target,
        .optimize = optimize,
        .crypto = crypto_backend,
        .@"crypto-approved-only" = crypto_approved_only,
    });
    const crypto_mod = crypto_dep.module("crypto");

    const mod = b.addModule("tls", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addOptions("build_options", build_options);
    mod.addImport("stdx", stdx_dep.module("stdx"));
    mod.addImport("crypto", crypto_mod);
    if (!native_crypto) {
        mod.link_libc = true;
        mod.linkSystemLibrary(c_libs.?.crypto, .{});
    }

    // Library-only mirrors of the standalone integration build scripts. The
    // distribution smoke compiles each mirror from the fetched root package.
    {
        const nonblocking_mod = b.addModule("tls_nonblocking", .{
            .root_source_file = b.path("integrations/tls-nonblocking/src/root.zig"),
            .target = target,
            .optimize = optimize,
        });
        nonblocking_mod.addImport("tls", mod);

        const std_mod = b.addModule("tls_std", .{
            .root_source_file = b.path("integrations/tls-std/src/root.zig"),
            .target = target,
            .optimize = optimize,
        });
        std_mod.addImport("tls", mod);
        // One PEM-to-`Bundle` decoder for both transports: tls-std's trust-store
        // walk delegates the decode to tls-nonblocking's `anchors`.
        std_mod.addImport("tls_nonblocking", nonblocking_mod);
        // `trust_store.zig` calls `Certificate.Bundle.rescan` only on macOS and
        // Mac Catalyst; Linux reads PEM files itself, so only those targets
        // need libc (#254).
        std_mod.link_libc = target.result.os.tag == .macos or
            target.result.os.tag == .maccatalyst;

        const ktls_mod = b.addModule("tls_ktls", .{
            .root_source_file = b.path("integrations/tls-ktls/src/root.zig"),
            .target = target,
            .optimize = optimize,
        });
        ktls_mod.addImport("tls", mod);
        // tls-ktls is Linux-only and reaches the kernel through std.os.linux
        // syscalls, so it needs no libc (#254).
    }

    // C ABI library (-Dcapi) (#30).
    // Produces libbaskingspot_tls.a (static) from src/capi.zig. Consumers link a compatible
    // libcrypto-family library. Installs include/baskingspot_tls.h alongside. Behind the
    // option so default builds are unaffected.
    //
    // It sits before the dependency-consumer early return: a consumer that
    // compiles C against the published header asks for this artifact through
    // Dependency.artifact, so it must exist in a dependency build. Everything
    // below this point is development graph a consumer never links.
    if (capi) {
        const capi_mod = b.createModule(.{
            .root_source_file = b.path("src/capi.zig"),
            .target = target,
            .optimize = optimize,
        });
        capi_mod.addOptions("build_options", build_options);
        capi_mod.addImport("stdx", stdx_dep.module("stdx"));
        capi_mod.addImport("crypto", crypto_mod);
        capi_mod.link_libc = true;

        // Zig 0.17's system-library search is paths-first and stops at the
        // module's own library paths, so the C ABI build must name libcrypto's
        // directory. pkg-config is the source of truth in the shell.
        const libdir_output = b.run(&.{ "pkg-config", "--variable=libdir", c_libs.?.crypto });
        const libdir = std.mem.trim(u8, libdir_output, " \t\r\n");
        if (libdir.len == 0) panic("libcrypto pkg-config libdir is empty", .{});
        capi_mod.addLibraryPath(.{ .cwd_relative = libdir });

        const crypto_cflags = b.run(&.{ "pkg-config", "--cflags-only-I", c_libs.?.crypto });
        var include_flags = std.mem.tokenizeAny(u8, crypto_cflags, " \t\r\n");
        var include_count: usize = 0;
        while (include_flags.next()) |flag| {
            const include_dir: []const u8 = if (std.mem.eql(u8, flag, "-I"))
                include_flags.next() orelse panic("pkg-config returned -I without a path", .{})
            else if (std.mem.startsWith(u8, flag, "-I"))
                flag[2..]
            else
                panic("unexpected pkg-config --cflags-only-I output: {s}", .{flag});
            if (include_dir.len == 0) panic("pkg-config returned an empty include path", .{});
            capi_mod.addSystemIncludePath(.{ .cwd_relative = include_dir });
            include_count += 1;
        }
        if (include_count == 0) {
            const includedir_output = b.run(&.{
                "pkg-config", "--variable=includedir", c_libs.?.crypto,
            });
            const include_dir = std.mem.trim(u8, includedir_output, " \t\r\n");
            if (include_dir.len == 0) panic("libcrypto pkg-config includedir is empty", .{});
            capi_mod.addSystemIncludePath(.{ .cwd_relative = include_dir });
        }

        const baskingspot_tls_lib = b.addLibrary(.{
            .name = "baskingspot_tls",
            .root_module = capi_mod,
            .linkage = .static,
        });
        // The self-hosted ELF archiver (the default for Debug) can emit
        // truncated/malformed archives in some CI environments even for a
        // clean single-object .a (ziglang/zig#25129). Using the LLVM toolchain
        // routes archiving through llvm-ar, which produces a well-formed
        // archive. Local builds never reproduced the bug; this guards CI.
        baskingspot_tls_lib.use_llvm = true;
        const install_lib = b.addInstallArtifact(baskingspot_tls_lib, .{});
        const install_header = b.addInstallFile(
            b.path("include/baskingspot_tls.h"),
            "include/baskingspot_tls.h",
        );

        const capi_step = b.step("capi", "Build the C ABI library (libbaskingspot_tls.a)");
        capi_step.dependOn(&install_lib.step);
        capi_step.dependOn(&install_header.step);

        // Also wire into the default install step so `zig build -Dcapi` alone
        // produces the artifacts without needing a named step.
        b.getInstallStep().dependOn(&install_lib.step);
        b.getInstallStep().dependOn(&install_header.step);
    }

    // Dependency consumers need only the exported modules. Keeping the
    // development graph root-only also keeps benchmark and test-runner packages
    // out of a core consumer's cache.
    if (b.pkg_hash.len != 0) return;

    // tls's test and benchmark harnesses own their C imports separately from
    // the provider package. Native never creates them.
    const c_modules: ?translate_c.Modules = if (native_crypto)
        null
    else
        translate_c.addModules(b, .{
            .target = target,
            .optimize = optimize,
            .libs = c_libs.?,
        });

    if (native_crypto) {
        const testingx_dep: ?*Build.Dependency = b.dependencyLazy("testingx", .{
            .target = target,
        }) catch null;
        const native_test_mod = b.createModule(.{
            .root_source_file = b.path("src/test_native.zig"),
            .target = target,
            .optimize = optimize,
        });
        native_test_mod.addOptions("build_options", build_options);
        native_test_mod.addImport("stdx", stdx_dep.module("stdx"));
        native_test_mod.addImport("crypto", crypto_mod);
        const native_core_test_mod = b.createModule(.{
            .root_source_file = b.path("src/test_native_core.zig"),
            .target = target,
            .optimize = optimize,
        });
        native_core_test_mod.addOptions("build_options", build_options);
        native_core_test_mod.addImport("stdx", stdx_dep.module("stdx"));
        native_core_test_mod.addImport("crypto", crypto_mod);
        const native_interop_test_mod = b.createModule(.{
            .root_source_file = b.path("src/test_native_interop.zig"),
            .target = target,
            .optimize = optimize,
        });
        native_interop_test_mod.addOptions("build_options", build_options);
        native_interop_test_mod.addImport("stdx", stdx_dep.module("stdx"));
        native_interop_test_mod.addImport("crypto", crypto_mod);
        var fixtures_mod: ?*Build.Module = null;
        if (testingx_dep) |dep| {
            const testingx_mod = dep.module("testingx");
            native_test_mod.addImport("testingx", testingx_mod);
            native_core_test_mod.addImport("testingx", testingx_mod);
            native_interop_test_mod.addImport("testingx", testingx_mod);
            const fixtures = b.createModule(.{
                .root_source_file = b.path("tests/fixtures/fixtures.zig"),
                .target = target,
                .optimize = optimize,
            });
            fixtures.addImport("testingx", testingx_mod);
            native_test_mod.addImport("fixtures", fixtures);
            native_core_test_mod.addImport("fixtures", fixtures);
            native_interop_test_mod.addImport("fixtures", fixtures);
            fixtures_mod = fixtures;
        }
        tests.addNativeSteps(b, .{
            .test_mod = native_test_mod,
            .core_test_mod = native_core_test_mod,
            .interop_test_mod = native_interop_test_mod,
            .fuzz = fuzz_mode,
            .testingx = testingx_dep,
        });
        if (native_oracle) {
            const oracle_libs = crypto_libs.resolve(b);
            const oracle_c = translate_c.addModules(b, .{
                .target = target,
                .optimize = optimize,
                .libs = oracle_libs,
            });
            const oracle_test_mod = b.createModule(.{
                .root_source_file = b.path("src/test_native_oracle.zig"),
                .target = target,
                .optimize = optimize,
            });
            oracle_test_mod.addOptions("build_options", build_options);
            oracle_test_mod.link_libc = true;
            oracle_test_mod.linkSystemLibrary(oracle_libs.crypto, .{});
            oracle_test_mod.addImport("stdx", stdx_dep.module("stdx"));
            oracle_test_mod.addImport("crypto", crypto_mod);
            oracle_test_mod.addImport("openssl_c", oracle_c.openssl_c);
            if (testingx_dep) |dep| {
                oracle_test_mod.addImport("testingx", dep.module("testingx"));
                oracle_test_mod.addImport("fixtures", fixtures_mod.?);
            }
            const oracle_tests = b.addTest(.{
                .root_module = oracle_test_mod,
                .test_runner = if (fuzz_mode) null else if (testingx_dep) |t|
                    .{ .path = t.path("src/runner.zig"), .mode = .simple }
                else
                    null,
            });
            const run_oracle = b.addRunArtifact(oracle_tests);
            run_oracle.has_side_effects = true;
            const oracle_step = b.step(
                "test-native-oracle",
                "Run the native differential X.509 tests against libcrypto",
            );
            oracle_step.dependOn(&run_oracle.step);
        }
        if (fixtures_mod) |fixtures| {
            examples_mod.addSteps(b, .{
                .target = target,
                .optimize = optimize,
                .tls_mod = mod,
                .fixtures_mod = fixtures,
            });
            bench_mod.addNativeSteps(b, @This(), .{
                .target = target,
                .tls_mod = mod,
                .crypto_mod = crypto_mod,
                .build_options = build_options,
                .fixtures_mod = fixtures,
                .stdx_mod = stdx_dep.module("stdx"),
            });
        }
        return;
    }

    const modules = c_modules.?;
    const libs = c_libs.?;
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/test.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_mod.addOptions("build_options", build_options);
    test_mod.link_libc = true;
    test_mod.linkSystemLibrary(libs.crypto, .{});
    test_mod.addImport("stdx", stdx_dep.module("stdx"));
    test_mod.addImport("crypto", crypto_mod);
    test_mod.addImport("openssl_c", modules.openssl_c);

    // testingx: plain-text test runner, benchmark harness, and comptime
    // fixtures. Lazy — only fetched when a development step is built, not
    // when consumers use tls as a library dependency.
    const testingx_dep: ?*Build.Dependency = b.dependencyLazy("testingx", .{
        // testingx declares no `optimize` option; the module is compiled at
        // the optimize mode of whatever artifact imports it.
        .target = target,
    }) catch null;
    const testingx_mod = if (testingx_dep) |dep| dep.module("testingx") else null;
    if (testingx_mod) |tm| test_mod.addImport("testingx", tm);

    // Test fixtures module — replaces the old test_fixtures symlinks.
    const fixtures_mod = b.createModule(.{
        .root_source_file = b.path("tests/fixtures/fixtures.zig"),
        .target = target,
        .optimize = optimize,
    });
    if (testingx_mod) |tm| fixtures_mod.addImport("testingx", tm);
    test_mod.addImport("fixtures", fixtures_mod);

    const c_mod = b.createModule(.{
        .root_source_file = b.path("bench/c.zig"),
        .target = target,
        .optimize = optimize,
    });
    c_mod.link_libc = true;
    c_mod.linkSystemLibrary(libs.crypto, .{});
    c_mod.addImport("openssl_c", modules.openssl_c);

    const c_ssl_mod = b.createModule(.{
        .root_source_file = b.path("bench/c_ssl.zig"),
        .target = target,
        .optimize = optimize,
    });
    c_ssl_mod.link_libc = true;
    c_ssl_mod.linkSystemLibrary(libs.ssl, .{});
    c_ssl_mod.linkSystemLibrary(libs.crypto, .{});
    c_ssl_mod.addImport("openssl_ssl", modules.openssl_ssl);

    tests.addSteps(b, .{
        .test_mod = test_mod,
        .fuzz = fuzz_mode,
        .testingx = testingx_dep,
        .tls_mod = mod,
        .fixtures_mod = fixtures_mod,
        .openssl_c = modules.openssl_c,
        .pty_c = modules.pty_c,
        .target = target,
        .optimize = optimize,
        .libs = libs,
    });

    bench_mod.addSteps(b, @This(), .{
        .target = target,
        .tls_mod = mod,
        .crypto_mod = crypto_mod,
        .c_mod = c_mod,
        .c_ssl_mod = c_ssl_mod,
        .openssl_c = modules.openssl_c,
        .openssl_ssl = modules.openssl_ssl,
        .build_options = build_options,
        .fixtures_mod = fixtures_mod,
        .stdx_mod = stdx_dep.module("stdx"),
        .libs = libs,
    });

    examples_mod.addSteps(b, .{
        .target = target,
        .optimize = optimize,
        .tls_mod = mod,
        .fixtures_mod = fixtures_mod,
    });
}
