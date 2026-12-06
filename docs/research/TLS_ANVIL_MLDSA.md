# TLS-Anvil and ML-DSA

Checked 2026-12-07 for [#250](https://github.com/baskingspot/tls/issues/250).

## Question

Can the TLS-Anvil suites exercise a tls endpoint whose certificate
authentication is ML-DSA?

## Answer

No, with the pinned Anvil v1.5.3, because its client never offers an ML-DSA
signature scheme.

The scheme identifiers do exist in the distribution. `lib/tls-core-7.7.0.jar`
(TLS-Attacker core, an Anvil dependency) defines `MLDSA44`, `MLDSA65`, and
`MLDSA87` in `SignatureAndHashAlgorithm`, mapped to 0x0904/0x0905/0x0906.
What it does not do is expose them as implemented:

```sh
jshell --class-path "TLS-Anvil.jar:$(ls lib/*.jar | tr '\n' ':')" <<'J'
import de.rub.nds.tlsattacker.core.constants.SignatureAndHashAlgorithm;
System.out.println(SignatureAndHashAlgorithm.getImplemented()
    .stream().filter(a -> a.name().contains("MLDSA")).count());
System.out.println(SignatureAndHashAlgorithm
    .getImplementedTls13SignatureAndHashAlgorithms()
    .stream().filter(a -> a.name().contains("MLDSA")).count());
System.out.println(SignatureAndHashAlgorithm.getTls13SignatureAndHashAlgorithms()
    .stream().filter(a -> a.name().contains("MLDSA")).count());
J
```

All three print 0. An Anvil client built from those implemented lists cannot
put 0x0904-0x0906 in `signature_algorithms`, so an ML-DSA server credential
has no common scheme and every handshake fails at scheme selection. Running
the catalogue with the credential measures that, not the implementation.

A repository code search for ML-DSA in `tls-attacker/TLS-Anvil` returns no
hits, but that search cannot speak for its dependencies, and it is not the
basis for this answer. Whether a later Anvil release changes its implemented
lists was not checked.

## What covers the gap instead

- `conformance/tests/test_tls13.py::test_tls13_ml_dsa_65_handshake_and_application_echo`
  starts the server harness with `TLS_CREDENTIAL=mldsa`, offers only
  ML-DSA-65, and has tlslite verify the CertificateVerify signature against
  the ML-DSA leaf with `dilithium_py`.
- The OpenSSL interop tests in `src/test/interop.zig` cover both directions
  against a C implementation: `s_server` verifying our ML-DSA signature and
  our server verifying `s_client`'s.

If TLS-Anvil adds ML-DSA to its implemented lists, the harness already accepts
`TLS_CREDENTIAL=mldsa`; only the pytest marker and a run would be needed.
