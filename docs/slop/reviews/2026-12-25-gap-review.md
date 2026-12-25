# Gap-closure review (2026-12-25)

Opus 5.6 reviewed the tls gap-closure range `6a3eae8..44800f2` (later
committed as `404ec40`) and the crypto fastp memcheck range `f841c32^..bd8ac6b`
on 2026-12-25. Both reviews returned NEEDS CHANGES; every actionable finding is
addressed below, and the crypto/tls fixes landed in `404ec40` and `2aa5984`.

## tls findings

| Finding | Severity | Disposition |
| --- | --- | --- |
| A returned `NewSessionTicket` event could be corrupted when a record completed one ticket and started the next, because the reassembly buffer compacted while the event borrowed it. | P1 | Fixed: a skip offset preserves the consumed prefix until the next receive; regression tests cover both the handshake engine and the extracted session. |
| `extractEstablished()` transferred the handshake reassembly buffer into the session, leaving direct core callers with a pointer into reusable or freed worker scratch. | P1 | Fixed: extraction clears the session buffer; callers bind persistent storage explicitly with `bindPostHandshakeStorage`; wrappers rebind. |
| The reassembly buffer must hold the pending fragment plus a completing record that starts another message. | P2 | Documented in the `Config`/session/wrapper docs; the overflow error is stated on the overflowing record. |
| The native-oracle fuzz workflow uploaded and cached only `zig-out/fuzz/`, losing oracle reproducers and coverage. | P2 | Fixed in `.github/workflows/fuzz.yml`: upload and cache paths include `zig-out/fuzz-native-oracle/`. |
| TLS-Anvil run metadata did not record the `CertificateDerivation` patch, and comments still said the framework jar was unmodified. | P2 | Fixed: `certificate_derivation` provenance block in client/server run metadata, tests for patched/unpatched/stale, corrected comments and fixture README. |
| Wrapper tests did not send a fragmented post-handshake message. | P2 | Added split `KeyUpdate` coverage through `tls_std` and split `NewSessionTicket` coverage through `tls_nonblocking`; core tests cover both engines and no-buffer behavior. |
| Fastp constant-time claims did not distinguish the crypto pin. | P2 | Fixed: docs state the coverage is in unreleased crypto after v0.1.0 and this tls commit pins v0.1.0. |
| The first consumer-gate record cited the wrong output path. | P2 | Removed; the `404ec40` record names the actual run output path. |
| Stale text in the guide, threat model, readiness page, session header, changelog, and evidence log. | P2 | Updated in the docs commit. |

## crypto findings

| Finding | Severity | Disposition |
| --- | --- | --- |
| The x86_64 memcheck test exercises only fastp's portable C field because Valgrind's synthetic CPUID has no ADX; MULX/AVX2/IFMA assembly variants were wrongly implied to be covered. | P1 | Fixed: the default test documents portable C, and a second test forces `fp_mulx` and `fp_mulx|fp_avx2` with reset curve states so MULX/AVX2 assembly runs under Valgrind (`f213f8e`, run `51866463389` passed on x86_64 and aarch64); IFMA/AVX-512 variants remain documented as outside. |
| The aarch64 skip was based on a false premise; Valgrind runs the generic NEON field, and only DIT/SVE2 variants are unavailable. | P2 | Skip removed; aarch64 memcheck runs the P-384/P-521 test; docs state generic NEON coverage and the DIT/SVE2 limit. |
| The cited memcheck evidence mixed run and job IDs. | P3 | Evidence references now use the actual run IDs; the test record is in `docs/slop/EVIDENCE.md`. |

## Residual limits

The x86_64 Valgrind runner covers portable C and forced MULX/AVX2 fields but
not IFMA/AVX-512, and aarch64 Valgrind masks the DIT/SVE2 HWCAP bits. The tls-level arm64
Memcheck script still skips P-521 handshake tests for the older reason recorded
in `PRODUCTION_READINESS.md`.
