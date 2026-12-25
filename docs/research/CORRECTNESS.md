# Correctness and conformance evidence

ztls correctness is built as layered evidence, not a single claim. The core remains
Sans-I/O and allocation-free; external harnesses wrap it only for conformance.

## Local correctness gate

Run the local correctness gate with:

```sh
just ci
```

The authoritative readiness status lives in `PRODUCTION_READINESS.md`.

`NEGATIVE_SPACE.md` is the supported-surface catalogue of malformed and
malicious peer inputs: each row names ztls's response and the test evidence or
an explicit gap. `THREAT_MODEL.md` defines the attacker capabilities,
defended attack classes, non-goals, and caller responsibilities.

## tlsfuzzer

`conformance/` contains a pytest/tlsfuzzer suite. The fixture starts
`conformance/zig-out/bin/tlsfuzzer_server`, a thin TCP wrapper around the Sans-I/O
`ServerHandshake`, on an ephemeral localhost port and fails if the server process
crashes before or during any test.

Run directly with:

```sh
just conformance/tlsfuzzer -q
```

The suite is protocol conformance evidence: it checks real wire behavior, alerts, and
state transitions against an independently maintained TLS test framework.

**Caveat:** tlsfuzzer tests the ztls server only. Client-side alert/state
behavior against a malicious server is not covered by this runner.

## Wycheproof boundary vectors

`zig build test` runs selected Wycheproof v1 vectors at ztls's crypto boundary.
On libcrypto builds these vectors exercise provider-backed primitives; they do
**not** claim that those primitives are implemented in this repository. The
crypto package supplied for native builds implements the primitive operations in
in-tree code and its vendored `fastp`/`fastpq` C and assembly, while ECDSA
P-256/P-384 and Ed25519 signing, RSA and Ed25519 verification, and the non-TLS
ECDSA pairings run in-tree or in the crypto package on every backend (see
`DESIGN.md` and `THREAT_MODEL.md`). The Wycheproof purpose is to verify wrapper
and seam behavior:

- AEAD AAD/nonce/tag plumbing
- invalid tag rejection through the backend
- X25519 byte order and shared-secret handling
- low-order/identity public key rejection mapped to `error.IdentityElement`

## Fuzzing

Fuzz targets are ordinary Zig tests using `std.testing.fuzz`. Run with Zig's fuzz
mode, for example:

```sh
just fuzz 100K
just fuzz-native 100K
```

`just fuzz` builds the OpenSSL root and runs every target; `just fuzz-native`
builds the native-reachable root (`src/test_native.zig`). The scheduled workflow
runs both under safe mode. The native root omits the stateful handshake model,
the differential X.509 chain target, and the name-constraints/SAN target; those
run only in the libcrypto root. The stateful handshake oracle resets both
post-handshake budgets on non-empty server application data, matching the
engine, and the 12-20 scheduled-failure reproducer is in the corpus. Remaining
fuzz gaps are tracked in GitHub issues; add a target here when it covers a new
surface.

The server `handleRecord` fuzz targets cover both the pre-auth boundary where
raw wire bytes first enter the Sans-I/O server and the connected post-auth
record-dispatch boundary. Post-auth fuzz seeds include cryptographically valid
application-data and KeyUpdate records so mutation can reach encrypted dispatch
paths instead of only AEAD authentication failures. `alert.parse` and
`RecordLayer.decrypt` are also fuzzed as local parser/record-boundary surfaces.

## Verification gates

Certificate path validation enforces RFC 5280 name constraints for DNS, IP,
rfc822Name, and URI GeneralName forms, with local chain fixtures covering
permitted and excluded DNS subtrees. The full bettertls harness remains external
suite work rather than local unit evidence.

The client and server handshakes carry explicit verification gates:

- client: Certificate, CertificateVerify, and server Finished must be verified
  before `clientFinished()` can promote to connected/application keys.
- server: client Finished must be verified before the server transitions to
  connected/application keys.

This mirrors rustls's proof-token idea in a Zig-appropriate form: the final
connected transition has an auditable local condition rather than relying on a
large implicit control-flow argument.


## External suite policy

Active readiness status lives in `PRODUCTION_READINESS.md`; suite scope and
skip lists live in `conformance/`. This file keeps only runner mechanics and
the rationale for each suite.
