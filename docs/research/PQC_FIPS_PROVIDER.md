# ML-DSA under a FIPS-validated provider

Checked 2026-12-07 for [#250](https://github.com/baskingspot/tls/issues/250).

## Question

`-Dcrypto-approved-only=true` narrows negotiation to an approved algorithm
table. It is not a FIPS 140-3 claim: the table says which algorithms a policy
covers, not which module ran. The open question is whether a validated
provider that implements ML-DSA is available in this environment, so the
approved-only suite can run against it.

## What the environment provides

- The devshell OpenSSL is 3.6.5. `openssl list -providers` reports only the
  default provider, and its `lib/ossl-modules` directory contains `legacy.so`
  and nothing else. There is no `fips.so` to load.
- nixpkgs `openssl` resolves to 3.5.9 (a different pin from the devshell) and
  also ships no FIPS provider module.
- nixpkgs `aws-lc` is 5.14.0 from the regular build, not the FIPS build. The
  installed `libcrypto-awslc.so` carries no FIPS module.
- No `aws-lc-fips` attribute exists in the evaluated nixpkgs set.

Commands:

```sh
openssl list -providers
ls "$(dirname "$TLS_OPENSSL_PKG_CONFIG_PATH")/../lib/ossl-modules"
nix eval --raw nixpkgs#openssl.outPath
nix eval --raw nixpkgs#aws-lc.version
nix eval --raw nixpkgs#aws-lc-fips.version   # attribute does not exist
```

## What upstream provides

OpenSSL 3.6's FIPS provider source includes ML-DSA-44/65/87 (OpenSSL 3.6
changes and `OSSL_PROVIDER-FIPS` both list them). Whether a given binary is
validated depends on the CMVP certificate, not on the source. A validated
OpenSSL 3.6 FIPS provider covering ML-DSA exists: Chainguard's module
received FIPS 140-3 certificate #5523 on 2026-09-15
(https://www.chainguard.dev/unchained/this-shit-is-hard-making-fips-boring-fast-and-post-quantum).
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
