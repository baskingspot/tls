# TLS-Anvil and ML-DSA

Checked 2026-12-07 for [#250](https://github.com/baskingspot/tls/issues/250).

## Question

Can the TLS-Anvil suites exercise a tls endpoint whose certificate
authentication is ML-DSA?

## Answer

No, with the pinned Anvil and with upstream as of the check.

The pinned tool is TLS-Anvil v1.5.3 (`conformance/build.zig.zon`). Its jar and
its `anvil-core` jar contain no ML-DSA signature scheme: unzipping every
class and reading the constant pools finds no `ML-DSA`, `MLDSA`, or
`Dilithium` string, and no 0x0904/0x0905/0x0906 identifier. The upstream
repository's code search also returns no ML-DSA hits, and the newest release
(v1.7.1, 2026-11-20) ships no zip asset to test.

```sh
unzip -p TLS-Anvil.jar '*.class' | strings | grep -iE 'mldsa|ml-dsa|dilithium'
unzip -p lib/anvil-core-2.3.4.jar '*.class' | strings | grep -iE 'mldsa|ml-dsa|dilithium'
gh api "search/code?q=ML-DSA+repo:tls-attacker/TLS-Anvil" --jq .total_count
```

An Anvil client that never offers 0x0904-0x0906 cannot select an ML-DSA
CertificateVerify, so an ML-DSA server credential has no common scheme and
every handshake fails at scheme selection. Running the catalogue with the
credential would measure that, not the implementation.

## What covers the gap instead

- `conformance/tests/test_tls13.py::test_tls13_ml_dsa_65_handshake_and_application_echo`
  starts the server harness with `TLS_CREDENTIAL=mldsa`, offers only
  ML-DSA-65, and has tlslite verify the CertificateVerify signature against
  the ML-DSA leaf with `dilithium_py`.
- The OpenSSL interop tests in `src/test/interop.zig` cover both directions
  against a C implementation: `s_server` verifying our ML-DSA signature and
  our server verifying `s_client`'s.

If TLS-Anvil adds ML-DSA, the harness already accepts
`TLS_CREDENTIAL=mldsa`; only the pytest marker and a run would be needed.
