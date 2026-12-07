# Shared helpers for the tls devShells, extracted from flake.nix.
#
# This is a plain function file (NOT a flake-parts module): it takes the
# overlay-configured `pkgs` and `lib` and returns the interdependent helpers as
# a `rec` attrset. flake.nix imports it once and inherits what it needs.
# Keeping the helpers here is the actual cleanup — the shell list in flake.nix
# is already short and readable; the helper `let` block was the mess.
#
# `pkgs` must already carry the mattware + rust-overlay overlays (applied in
# flake.nix) so pkgs.rust-bin / pkgs.zig_0_17 resolve. This file never touches
# `inputs` (which is unavailable inside perSystem anyway).
{ pkgs, lib }:
rec {
  # Upstream ast-grep, not a wrapper. The shared shell already supplies
  # `baskingspot-lint` for the house rules, and `just lint-zig` passes the
  # repo's own `rules/*.yml` with `--rule`, so a configured wrapper has no
  # caller. The old mattware overlay provided one; nixpkgs does not.
  ast-grep = pkgs.ast-grep;

  rustToolchain = pkgs.rust-bin.fromRustupToolchainFile ../bench/rustls/rust-toolchain.toml;

  # nixpkgs boringssl ships headers (dev) and libcrypto/libssl .so (out) but no
  # pkg-config files. Synthesize minimal libcrypto.pc and libssl.pc so the
  # existing linkSystemLibrary paths resolve BoringSSL, and benchmark baselines
  # can link BoringSSL libssl.
  boringsslPc = pkgs.symlinkJoin {
    name = "boringssl-pkgconfig";
    paths = [
      (pkgs.writeTextDir "libcrypto.pc" ''
        prefix=${pkgs.boringssl.dev}
        exec_prefix=${pkgs.boringssl}
        libdir=${pkgs.boringssl}/lib
        includedir=${pkgs.boringssl.dev}/include

        Name: libcrypto
        Description: BoringSSL libcrypto
        Version: ${pkgs.boringssl.version}
        Libs: -L''${libdir} -lcrypto
        Cflags: -I''${includedir}
      '')
      (pkgs.writeTextDir "libssl.pc" ''
        prefix=${pkgs.boringssl.dev}
        exec_prefix=${pkgs.boringssl}
        libdir=${pkgs.boringssl}/lib
        includedir=${pkgs.boringssl.dev}/include

        Name: libssl
        Description: BoringSSL libssl
        Version: ${pkgs.boringssl.version}
        Libs: -L''${libdir} -lssl
        Cflags: -I''${includedir}
      '')
    ];
  };

  # OpenSSL 3.5 is the current LTS line. 3.6 was a feature release that went
  # end of life upstream on 2026-11-01, so nixpkgs removes it; nixpkgs already
  # defaults to 3.5.
  openssl = pkgs.openssl_3_5;

  # nixpkgs now ships AWS-LC with a symbol prefix (and suffixed library names).
  # translate-c cannot evaluate the BORINGSSL_ADD_PREFIX aliases, so every
  # shell links the unsuffixed build; build.zig still resolves the library
  # names through pkg-config so the suffixed names keep working (#223).
  awsLc = pkgs.aws-lc.override { symbolPrefix = null; };

  # commonHook is interpolated into backendShell's shellHook and used directly
  # by the base shell. It isolates the Zig caches by compiler version. The
  # BoringSSL path references boringsslPc when a shell calls commonHook.
  commonHook = zig-tools: ''
    unset NIX_CFLAGS_COMPILE
    unset PKG_CONFIG_PATH
    unset ZIG_LOCAL_CACHE_DIR
    unset ZIG_GLOBAL_CACHE_DIR
    export ZIG_LOCAL_CACHE_DIR=.zig-cache/${zig-tools.zig.version}
    export ZIG_GLOBAL_CACHE_DIR="''${XDG_CACHE_HOME:-$HOME/.cache}/zig/${zig-tools.zig.version}"
    # Zip-dep fetch writes tmp/<random>.zip under the global cache without
    # creating tmp/ first on a fresh cache, which fails with 'failed to create
    # temporary zip file: FileNotFound' (ziglang #31964). Keep the directory
    # until the pinned Zig carries the fix.
    mkdir -p "$ZIG_GLOBAL_CACHE_DIR/tmp"
    export TLS_OPENSSL_PKG_CONFIG_PATH=${openssl.dev}/lib/pkgconfig
    export TLS_OPENSSL_LIB_DIR=${openssl.out}/lib
    export TLS_AWS_LC_PKG_CONFIG_PATH=${awsLc.dev}/lib/pkgconfig
    export TLS_AWS_LC_LIB_DIR=${awsLc}/lib
    export TLS_BORINGSSL_PKG_CONFIG_PATH=${boringsslPc}
    export TLS_BORINGSSL_LIB_DIR=${pkgs.boringssl}/lib
    # The memory gate builds with the Nix loader and glibc so valgrind runs
    # inside the closure instead of against the runner's stripped system
    # ld.so, which valgrind cannot redirect on x86_64. Linux-only: Darwin has
    # no glibc, and the gate refuses to run there.
    ${lib.optionalString pkgs.stdenv.hostPlatform.isLinux ''
      export TLS_DYNAMIC_LINKER=${pkgs.stdenv.cc.bintools.dynamicLinker}
      export TLS_GLIBC_LIB_DIR=${pkgs.glibc}/lib
    ''}
    # uv's managed Python does not read the NixOS CA bundle by default, so the
    # pinned tlsfuzzer driver download in
    # conformance/tests/test_tls13_mlkem.py fails certificate verification.
    # Python's ssl module reads SSL_CERT_FILE.
    export SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
    # Some devShell packages propagate the nixpkgs default-line openssl into
    # PATH ahead of the pinned one. Prepend so the CLI interop peer rides the
    # pinned 3.6 line, not whatever the default propagates.
    export PATH=${openssl.bin}/bin:$PATH
  '';

  # The tools the shared modules do not supply. The base, shell, terraform,
  # and zig shells are composed in through `inputsFrom`; these are tls's own.
  commonPackages =
    (with pkgs; [
      ast-grep
      benchstat
      binutils
      coreutils # timeout bounds the independent OpenSSL integration peer.
      curl
      git
      go
      jdk
      jq
      llvm
      openssl.bin
      patchelf # check-memory points the diagnostics at the closure loader.
      pkg-config
      rustToolchain
      uv
      rsync
      ssm-session-manager-plugin
      txtar
    ])
    ++ lib.optionals pkgs.stdenv.isLinux (
      with pkgs;
      [
        perf
        valgrind
      ]
    );

  # The compiler a shell is built around, from the version string the flake
  # module uses. commonHook keys the Zig cache off this
  # value, so a shell that composes another toolchain must pass its own or the
  # compiler and the cache dirs disagree. zls comes from the module's shell,
  # not from here.
  zigTools =
    version:
    let
      v = builtins.replaceStrings [ "." ] [ "_" ] version;
    in
    {
      zig = pkgs."zig_${v}";
    };

  # The OpenSSL package paths shared by the openssl and docs shells
  # (previously triplicated in flake.nix).
  opensslBackend = {
    pkgConfigPath = "${openssl.dev}/lib/pkgconfig";
    packages = [
      openssl.dev
      openssl.out
    ];
  };

  backendShell =
    {
      name,
      inputsFrom,
      pkgConfigPath,
      packages,
      zig-tools,
    }:
    pkgs.mkShell {
      inherit name inputsFrom;
      packages = commonPackages ++ packages;
      shellHook = ''
        ${commonHook zig-tools}
        export PKG_CONFIG_PATH=${pkgConfigPath}''${PKG_CONFIG_PATH:+:''${PKG_CONFIG_PATH}}
      '';
    };
}
