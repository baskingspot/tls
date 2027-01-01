<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/static/logo-dark.svg">
    <img src="docs/static/logo.svg" alt="tls" height="48">
  </picture>
</h1>

TLS 1.3 in Zig: a sans-I/O engine over caller-owned buffers, with blocking, nonblocking, and kTLS integrations.

**The default `native` backend is production-supported.** Its primitives have
two independent reviews at refs `3527720` and `0c7fc5a`, and the `tls`
integration was audited at `39b8473` with fixes through `d460811` and a
verification pass at `d4cd2f8`. Native runs in the x86_64 and aarch64 Linux CI
lanes, the scheduled TLS-Anvil client and server workflows, tlsfuzzer, and the
native fuzz job. See `PRODUCTION_READINESS.md` for the current run records and
the remaining limits. Selecting a libcrypto backend does not move ECDSA
P-256/P-384 or Ed25519 signing, RSA or Ed25519 verification, or P-521 signing
out of tree.

Native compiles vendored `fastp` and `fastpq` C and assembly on supported
targets. ML-DSA signing can reach about 170 KiB of stack and `fastp` up to
56 KiB; reserve 192 KiB per signing thread. Both engines initialise lazily and
curve initialisation is a spin wait that is not fork-safe; on Granite Rapids,
Emerald Rapids, and client cores with the same prefetcher, callers must disable
speculative store bypass process-wide. The native fastp work pool falls back to
`page_allocator` when all eight slots are busy, so not every primitive buffer is
caller-owned.

Native does not support encrypted PEM. A native server needs an ECDSA
P-256/P-384 (or P-521 where the compiled fastp engine backs it), Ed25519,
ML-DSA, or RSA credential. Native loads Ed25519 keys,
verifies Ed25519 chain signatures, and signs and verifies Ed25519
CertificateVerify.

The engine is a TLS 1.3 state machine. You feed it the bytes you read off the
wire and it hands back the bytes to write. The socket, the event loop, and the
buffers stay yours. The `tls_std`, `tls_nonblocking`, and `tls_ktls` modules
drive that engine over a transport; the core never opens one.

If the first handshake pays for provider RNG setup, call `try tls.warmCrypto();`
at [startup](https://baskingspot.dev/tls/#before-the-first-handshake). Native does nothing.

The libcrypto builds are faster than OpenSSL's libssl on every comparable
application-data row measured, on x86_64, aarch64, and macOS Apple Silicon.
Against rustls they win every AES-GCM row on x86_64 and macOS and 26 of 30 on
the aarch64 `c7g.2xlarge` capture (trailing by 0.7-5.6% on 16B and 128B
server-to-client rows), and lose on small ChaCha20 records.

The engine is in production use. The test suite is 1,269 tests on the OpenSSL
lane (1,260 passed, 9 skipped) and 1,154 in the native main root (1,146 passed,
8 skipped), plus separate native core and socket-interop roots, with fuzzing on
the parser, record-decrypt, stateful handshake, and differential X.509 surfaces,
four crypto backends, and conformance runs against TLS-Anvil and tlsfuzzer on
all four backends. The API is not frozen, so pin a version.

## What is in it

- [Why this exists](https://baskingspot.dev/tls/#why-this-exists): when to reach for it, when to use something mature instead, and what the engine and libcrypto each do. TLS 1.3 only, on Linux and macOS.
- [Supported surface](https://baskingspot.dev/tls/#supported-surface): what CI exercises, what the caller owns, and what is out of scope. Native crypto is the default production backend; OpenSSL, AWS-LC, and BoringSSL are also production choices.
- [The buffer model](https://baskingspot.dev/tls/#the-buffer-model): the engine owns the protocol, you own every buffer, and `RecordBuffer` frames a byte stream into records.
- [The drive loop](https://baskingspot.dev/tls/#the-drive-loop): working client and server code, the `pending_write` interlock, close semantics, and peer alerts.
- [Credentials and negotiation](https://baskingspot.dev/tls/#credentials-and-negotiation): server credentials, external PSKs, certificate policy, tickets, SNI, ALPN, and the RFC 10024 hybrid groups.
- [Integrations](https://baskingspot.dev/tls/#integrations): blocking streams, epoll, io_uring, and kTLS.
- [C ABI](https://baskingspot.dev/tls/#c-abi): the partial, client-only C surface: `baskingspot_tls_*`, `include/baskingspot_tls.h`, and `libbaskingspot_tls.a`.
- [Performance](https://baskingspot.dev/tls/#performance): the AES-128-GCM headline row against rustls and libssl, three n=10 captures, and where it loses.

Not implemented:

- Sockets, trust stores, and `connect()` in the core: `tls_std` has those on `std.Io.net`, and `tls_ktls` hands the data plane to the kernel. Every other transport is yours to drive. The `tls_nonblocking` and `tls_std` trust-store loaders follow different OS-store policies; see their READMEs.
- TLS 1.2, DTLS, and Windows: out of scope, with no downgrade target.
- Exporters: not planned until someone asks for one.

## Install

```sh
zig fetch --save https://baskingspot.dev/tls/v0.13.0.tar.gz
```

Add the module to your build:

```zig
const tls = b.dependency("tls", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("tls", tls.module("tls"));
```

Then import it:

```zig
const tls = @import("tls");
```

`std.crypto.tls` exists, so a file that imports both should bind this module as
`tlsx`.

The same dependency exposes `tls_std`, `tls_nonblocking` (caller-driven server),
and `tls_ktls` (Linux).
The [guide](https://baskingspot.dev/tls/#install) has the full setup.

The default `native` backend uses `std.crypto`, in-tree primitives, and the
crypto package's vendored fastp/fastpq engines on supported targets. It needs
no libcrypto headers, library, or `pkg-config`. `-Dcrypto=auto` remains
selectable and detects OpenSSL, AWS-LC, or BoringSSL from the selected headers.

For a production build, set `.crypto = .openssl` or `.crypto = .@"aws-lc"` in
`b.dependency`. The corresponding root build flags are `-Dcrypto=openssl` and
`-Dcrypto=aws-lc`.

An explicit libcrypto build needs `pkg-config`. The module calls
`linkSystemLibrary("crypto")`, and the C ABI step runs `pkg-config --variable=libdir
libcrypto` directly, so supplying a library path is not enough:

```nix
buildInputs = [ pkgs.openssl.dev pkgs.openssl.out pkgs.pkg-config ];
PKG_CONFIG_PATH = "${pkgs.openssl.dev}/lib/pkgconfig";
```

Without the `.pc` file a libcrypto build fails while translating the headers
with a message about the dynamic system library `crypto` and no search paths.

The symbol prefix is a packaging choice, not an aws-lc default: nixpkgs
enables it (`symbolPrefix = "AWS_LC"`, nixpkgs 5.14 and later), while
distribution builds such as Wolfi's ship the library unprefixed. Zig's
translate-c cannot evaluate the prefixed header's `BORINGSSL_ADD_PREFIX`
aliases, and defining `BORINGSSL_PREFIX` on the command line fails the same
way. Under nixpkgs, build the unprefixed package for the dependency,
`aws-lc.override { symbolPrefix = null; }`. It still installs
`libcrypto-awslc.so`, which tls resolves through pkg-config.

Native verifies RSA PKCS#1 v1.5 certificate-chain signatures and RSA-PSS
CertificateVerify with SHA-256, SHA-384, and SHA-512, signs RSA-PSS
CertificateVerify, and supports P-521/SHA-512 where the compiled fastp engine
backs it. It loads unencrypted P-256/P-384 PKCS#8 and SEC1 keys, RSA private
keys, Ed25519 keys, and ML-DSA seeds from PEM and DER. The library also
compiles vendored C and assembly from `baskingspot/crypto` v0.1.1 (`fastp` for
P-384/P-521 and `fastpq` for ML-KEM/ML-DSA on supported targets), so the partial
C ABI is not the only C source in a build.

The library and every integration module build on Zig 0.17.

## Documentation

- The [guide](https://baskingspot.dev/tls/) covers the buffer model, the drive loop, and working client and server code.
- The [API reference](https://baskingspot.dev/tls/api/) documents every public declaration.
- [`examples/`](examples/) has in-memory, TCP, epoll, and io_uring programs. CI builds and runs them.
- [`PRODUCTION_READINESS.md`](PRODUCTION_READINESS.md) is the single source of truth for status.
- Design notes, the threat model, and the performance evidence live under [`docs/research/`](docs/research/).
- [`SECURITY.md`](SECURITY.md) is the security policy.

## Work on it

```sh
just ci
```

Direnv loads the dev shell, which provides the toolchain and the OpenSSL
backend. `just` lists the recipes, and `just ci` runs what CI runs.

## License

Apache-2.0. See `LICENSE`. Code adapted from Zig's standard library is covered by
`LICENSE-ZIG`. The logo files in `docs/static/` are baskingspot marks and are not
covered by either. See `docs/static/LICENSE`.

## How it's made

Built with LLM assistance. [How, in detail](https://github.com/baskingspot/.github/blob/main/docs/AI.md).

<a href="https://github.com/baskingspot"><img src="https://raw.githubusercontent.com/baskingspot/.github/main/brand/assets/badge.svg" alt="baskingspot" height="24"></a>
