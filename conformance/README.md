# TLS conformance

Wire-level TLS 1.3 conformance tests for tls using [`tlsfuzzer`](https://github.com/tlsfuzzer/tlsfuzzer).

The pytest fixture builds against `conformance/zig-out/bin/tlsfuzzer_server`, starts it on an ephemeral localhost port, verifies it accepts TCP connections, and fails the test if the server process crashes before or during a conversation.

Run from the repo root:

```sh
just tlsfuzzer
just tlsfuzzer -q
just tlsfuzzer -k handshake
```

The current suite is intentionally small but real: it performs TLS 1.3 X25519 handshakes against the tls Sans-I/O server wrapper across all three mandatory cipher suites, validates ServerHello, EncryptedExtensions, Certificate, CertificateVerify, Finished, sends client Finished, exchanges application data, and closes with `close_notify`. It also covers KeyUpdate(update_requested), malformed KeyUpdate rejection, corrupted application-data MAC rejection, oversized record rejection, close_notify before handshake, garbage pre-handshake bytes, premature Finished, empty/truncated record handling, malformed ClientHello key_share parsing, and unsupported-cipher/unshared-ALPN ClientHello failures.

This is the CI-gated external protocol-conformance harness for the supported tls server surface. New TLS features should add matching tlsfuzzer conversations in this directory before being treated as supported.

### TLS-Anvil

TLS-Anvil provides ~408 RFC-based server and client tests. The runner (`just anvil-server`) starts the tls harness and executes the upstream suite. Results are captured under `zig-out/anvil/server/<timestamp>/`.

Result normalization and skip-list enforcement are scaffolded by two steps: `anvil-adapter` converts TLS-Anvil output directories into `report.normalized.json`, then `anvil-report` applies the skip list and writes summaries. The adapter is covered by synthetic real-output-shape tests and rejects unfinished raw TLS-Anvil runs by default; `--allow-partial` is only for local audit/debug.

The real server suite is wired as a dedicated GitHub Actions workflow, `.github/workflows/tls-anvil-server.yml`, on `workflow_dispatch` and a weekly schedule. It runs the same sequential settings used for accepted local evidence, strict-normalizes with `just anvil-report-dir`, and uploads summary/provenance/log artifacts without `keyfile.log`.

The client suite has the same local runner shape and a manual workflow in `.github/workflows/tls-anvil-client.yml`. `just anvil-client` launches TLS-Anvil in client mode, writes a trigger script that starts `zig-out/bin/anvil_client` for each handshake, uses the same strict adapter/report path, and captures run metadata plus TLS-Anvil command/stdout/tool logs under `zig-out/anvil/client/<timestamp>/`. Client stderr is captured per invocation: the trigger is a small generated stdlib-Python script (no shell/`date` dependency) that takes a single `time.time_ns()` snapshot for both its subsecond UTC stamp and its integer `epoch_ns` identity, `exec`s the client via `os.execv` into its own `logs/anvil_client_invocations/invocation-<epoch_ns>-<pid>.stderr` file (created exclusively, so no invocation can silently overwrite another) with a UTC/epoch_ns/PID start record, while `logs/anvil_client.invocations.log` is a one-line-per-invocation ledger indexing those files (intentional change from the previous single concatenated `anvil_client.stderr.log`, made so individual test-case failures such as the #91 KeyUpdate case can be attributed; trigger-internal log failures exit 125 loudly before exec). The latest strict client workflow derives an attempted TLS 1.3 surface and exits cleanly with the visible #52 `expected_failed` bucket. The workflow is intentionally separate from PR `just ci`; BoGo is durably deferred in `docs/research/BOGO_DEFERRED.md`.

The same workflow also grades a C client, `conformance/src/anvil_client_c.c`
(#256). That client sees only `include/baskingspot_tls.h` and
`libbaskingspot_tls.a`: it queries the opaque handle size, drives the
handshake through `baskingspot_tls_client_start` /
`baskingspot_tls_client_handle_record`, echoes application data, answers
KeyUpdate through the flattened event, replies to a failure with the alert the
event names, and sends `close_notify`. The Zig harness imports the engine's
module directly, so a wrong `extern struct`, a `callconv(.c)` argument slip,
or a lost event slice cannot show up there; the C run is what surfaces it.
`just anvil-client-c` runs it locally and `just anvil-ci-client-c` runs the
CI-shaped sequential capture, with the same adapter, skip list, and strict
parent report as the Zig client. A bare `zig build` builds it only for a
libcrypto backend, because the C ABI refuses the native one.

```sh
# Run the CI-shaped TLS-Anvil server suite locally into a deterministic dir:
just anvil-ci-server zig-out/anvil/server/manual 5400

# Run the CI-shaped TLS-Anvil client suite locally into a deterministic dir:
just anvil-ci-client zig-out/anvil/client/manual 5400

# Adapt and normalize a TLS-Anvil output directory:
just anvil-report-dir zig-out/anvil/server/<timestamp>
just anvil-report-dir zig-out/anvil/client/<timestamp>

# Or normalize an already-adapted results JSON against the skip list:
just anvil-report test_fixtures/anvil_report_synthetic.json
```

The report script:
- classifies every test as expected_skipped, expected_failed, not_attempted, passed, failed, errored, or unexpected_skipped;
- treats TLS-Anvil server/client endpoint-mode mismatches as not_attempted, not evidence of feature conformance;
- flags unexpected_pass (skip-list deferred feature that actually passed — license-to-claim);
- flags unexpected_fail (unskipped test that failed — regression candidate);
- flags expected_failed (failed test whose structured failure combinations match a documented non-actionable class, currently DSA-root TLS 1.3 certificate combinations under #52);
- reports unmatched_skip_patterns and expected_skip_count_by_reason to catch stale or overbroad skip rules;
- writes `summary.json` (machine-readable) and `summary.txt` (human-readable).

The parser exits 0 only when the report has no unexpected pass/fail/skipped classifications; it exits 1 when review is required. Synthetic parser tests and wrapper helper tests run in `just ci`; real TLS-Anvil server execution runs in the dedicated scheduled/manual workflow, while client execution has a manual workflow with strict normalized evidence.

### ML-DSA and TLS-Anvil

TLS-Anvil cannot exercise ML-DSA. Its TLS-Attacker dependency defines the MLDSA44/65/87 scheme constants, but Anvil v1.5.3 excludes all three from `getImplemented()`, `getImplementedTls13SignatureAndHashAlgorithms()`, and `getTls13SignatureAndHashAlgorithms()`, so its client never offers 0x0904-0x0906. A tls server configured with an ML-DSA credential has no common scheme to negotiate. Anvil runs use the ECDSA/RSA/Ed25519 credentials; the harness also accepts `TLS_CREDENTIAL=mldsa` for an Anvil that offers it. `docs/research/TLS_ANVIL_MLDSA.md` has the commands.

The protocol-level ML-DSA gate is `tests/test_tls13.py::test_tls13_ml_dsa_65_handshake_and_application_echo`: the server harness starts with `TLS_CREDENTIAL=mldsa`, the ClientHello offers only ML-DSA-65, and `ExpectCertificateVerify(sig_alg=SignatureScheme.mldsa65)` makes tlslite verify the CertificateVerify signature against the ML-DSA leaf with `dilithium_py`. The OpenSSL interop tests in the repository root cover the same signature against a C implementation.

### Crypto backends

The default backend is `native`, which is for development and iteration, not
production. From the repository root, run the native suite with:

```sh
just conformance/ci-native
```

This command forwards `-Dcrypto=native` to tls. It includes both OpenSSL interop directions and the tlsfuzzer cases.

Run `just conformance/ci` or `just conformance/tlsfuzzer-auto` for the
auto-detected libcrypto control. Run `just conformance/tlsfuzzer-openssl` for an
explicit OpenSSL run. Run `just conformance/tlsfuzzer` for the default native
suite without the helper tests. Production builds must select
`-Dcrypto=openssl` or `-Dcrypto=aws-lc`.

The client wrapper accepts `TLS_CA_FILE` for trust anchors and `TLS_HOST_NAME` for hostname verification. `TLS_CLIENT_GROUP` adds a selected classical or hybrid group to the offer. Standalone ML-KEM names are rejected with `UnknownClientGroup` until the wrapper grows a standalone configuration path; they never fall through to the default offer. The OpenSSL cases cover chain and hostname failures, P-384 ECDH, P-384 CertificateVerify, and hybrid negotiation outcomes.

A separate socket server crafts malformed ServerHello key shares. P-256 and P-384 cases cover off-curve, infinity, and truncated points. Each case asserts the client's exact `illegal_parameter` alert record. EOF or another alert fails the test.

The test server reports its backend and cryptographic capabilities through `--capabilities`. A `requires_capability` marker binds a test to one or more capability names. Every name must exist and hold a boolean value. An empty marker or the string-valued `backend` key produces an error.

A false capability produces an `UNSUPPORTED` result. The fixture attaches a user property to the skip. The final summary counts that property rather than the skip text. A direct `pytest.skip("UNSUPPORTED ...")` remains an ordinary skip.

A `requires_capability_false` marker selects a negative control only when its capability is false. A `secp384r1_mlkem1024` offer has a control that requires `handshake_failure`. RSA server cases use `private_key.rsa_pss_rsae_sha256`, because RSA-PSS verification does not imply RSA private-key loading or signing.

BoGo has no runner in this tree. `docs/research/BOGO_DEFERRED.md` records that decision. The real TLS-Anvil catalogues run separately from these native commands.
