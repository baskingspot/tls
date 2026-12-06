# ML-DSA under a FIPS-validated provider

Checked 2026-12-07 for [#250](https://github.com/baskingspot/tls/issues/250).

## Question

`-Dcrypto-approved-only=true` narrows negotiation to an approved algorithm
table. It is not a FIPS 140-3 claim: the table says which algorithms a policy
covers, not which module ran. The open question is whether a validated
provider that implements ML-DSA is available in this environment, so the
approved-only suite can run against it.

## What the environment provides

Devshell OpenSSL is 3.6.5 and loads only the default provider. Its module
directory contains `legacy.so` and no `fips.so`:

```sh
openssl list -providers                       # default, 3.6.5
modules=$(openssl version -m | sed -E 's/^MODULESDIR: "(.*)"$/\1/')
ls "$modules"                                 # legacy.so only
```

The devshell AWS-LC is 5.11.0 (`$TLS_AWS_LC_LIB_DIR`). It is not the FIPS
build: the FIPS build compiles the power-on self-test path into the library,
and the symbols are absent:

```sh
strings "$TLS_AWS_LC_LIB_DIR/libcrypto.so" |
    grep -c 'BORINGSSL_bcm_power_on_self_test\|BORINGSSL_integrity_test'   # 0
```

The registry nixpkgs is a different pin from the devshell: `openssl` 3.5.9
and `aws-lc` 5.14.0, neither with a FIPS module, and no `aws-lc-fips`
attribute exists:

```sh
nix eval --raw nixpkgs#openssl.version    # 3.5.9
nix eval --raw nixpkgs#aws-lc.version     # 5.14.0
nix eval --raw nixpkgs#aws-lc-fips.version  # attribute does not exist
```

## What upstream provides

OpenSSL 3.6's FIPS provider source includes ML-DSA-44/65/87 (OpenSSL 3.6
changes and `OSSL_PROVIDER-FIPS` both list them). Whether a given binary is
validated depends on the CMVP certificate, not on the source. A validated
OpenSSL 3.6 FIPS provider covering ML-DSA exists: Chainguard's module holds
FIPS 140-3 certificate #5523, listed by NIST at
https://csrc.nist.gov/projects/cryptographic-module-validation-program/certificate/5523
and described by the vendor at
https://www.chainguard.dev/unchained/this-shit-is-hard-making-fips-boring-fast-and-post-quantum.
It is distributed through Chainguard's images and registry, not through
nixpkgs or the tls devshell.

## Consequence

An ML-DSA run inside a validated module cannot be produced from this
environment. Doing it requires a validated provider distribution — a
Chainguard FIPS image or a module built from the validated OpenSSL release —
and the build, installation, and operational-environment conditions of that
module's Security Policy. Building with `enable-fips` and passing
`openssl fipsinstall` establishes a functional FIPS-provider run; it does not
by itself establish a validated deployment. That is an operator step, not a
code change in this repository.

The approved-only suite still exercises the algorithm policy: it runs the
in-memory ML-DSA handshakes with only approved algorithms offered, using the
default provider. `PRODUCTION_READINESS.md` states the difference.
