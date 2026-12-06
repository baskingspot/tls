# Implementation review: #250 at `14cefdd`

## Required fixes

1. **P2 — Correct the TLS-Anvil limitation’s factual basis.**  
   **Evidence:** `docs/research/TLS_ANVIL_MLDSA.md:14–24`, `conformance/README.md:57`, `PRODUCTION_READINESS.md:44`.  
   The pinned distribution **does contain** `MLDSA44/65/87`, in `lib/tls-core-7.7.0.jar`’s `SignatureAndHashAlgorithm`, mapping to `0x0904/0905/0906`. I confirmed the installed jar is byte-identical to the pinned package. Searching only `TLS-Anvil.jar` and `anvil-core` misses the dependency that owns these constants.  
   The useful limitation remains: JShell inspection shows all three absent from `getImplemented()`, `getImplementedTls13SignatureAndHashAlgorithms()`, and `getTls13SignatureAndHashAlgorithms()`. That supports an implementation/catalogue limitation, **not nonexistent scheme identifiers**. Searching the Anvil repository alone also cannot establish what its dependencies implement.  
   **Smallest fix:** cite the actual enum and filtering evidence; replace “no ML-DSA scheme” in all three documents with the narrower supported statement. Leave newer upstream support unproven unless its dependencies are inspected.

2. **P2 — Wire the new client-auth interop tests into the native gate.**  
   **Evidence:** new tests at `src/test/interop.zig:486–526`; `src/build/tests.zig:45–56` still runs the native interop binary with only `--filter=Ed25519`.  
   Thus `zig build test -Dcrypto=native` does not run either new foreign-peer ML-DSA client-auth test. Native/native handshakes and the server-side tlsfuzzer conversation do not replace this bidirectional client-auth interoperability evidence.  
   **Smallest fix:** extend the native interop filter to include `ML-DSA` and update its stale comments, including `src/test_native_interop.zig:1`. I manually ran the existing native interop binary with `--filter=ML-DSA`: **14 passed, none skipped**, so no implementation expansion is needed.

## Optional improvements

3. **P2 — Distinguish unsupported signing from a broken key loader.**  
   **Evidence:** `conformance/src/tlsfuzzer_server.zig:153–160`, `conformance/tests/test_tls13.py:202`, `conformance/conftest.py:151–175`.  
   Every `testMldsaSigner()` error becomes capability `false`, which produces a successful pytest invocation with an `UNSUPPORTED` exclusion. A malformed fixture or loader regression can therefore suppress this particular gate. Root unit tests provide additional protection, so this is not evidence that current runs skipped. Both reviewed backends actually passed the conversation.  
   **Smallest fix:** derive unsupported status from declared signing support; propagate/fail unexpected loader errors when signing is supported.

4. **P3 — Tighten fixture-drift guards and describe the borrowing assertion precisely.**  
   **Evidence:** `src/test/mldsa_wycheproof.zig:51–53,104–117`; `tests/fixtures/wycheproof/README.md:55–56`.  
   The borrowing assertion is valid but checks **only the first public-key string**, not all parsed strings. Counts protect against empty/truncated execution, but `algorithm` is unused, `acceptable == 0` is not asserted, and positive/negative bucket counts are merely nonzero. Accidental result-label drift toward `acceptable` could weaken coverage without changing totals. This is not occurring in the pinned files.  
   **Smallest fix:** narrow the borrowing prose; assert the expected algorithm and zero acceptable cases. Exact verdict-bucket counts would further strengthen refresh checks.

5. **P3 — Qualify the validated-provider build instructions.**  
   **Evidence:** `docs/research/PQC_FIPS_PROVIDER.md:47–51`.  
   `enable-fips` plus successful `openssl fipsinstall` does not by itself establish a validated deployment. The earlier certificate-versus-source distinction is good, but this sentence could undo it.  
   **Smallest fix:** require the applicable module Security Policy’s build, installation, and operational-environment conditions; otherwise describe the result as a functional FIPS-provider run, not validated-module evidence.

## Checks that held up

- **Wycheproof policy is appropriate for the fixed empty-context seam.** Every case reaches `crypto.mldsa.verify`; no context-bearing case is filtered beforehand. The six valid nonempty-context signatures must fail specifically with `SignatureVerificationFailed`. The fifteen invalid nonempty-context cases are explicitly outside the verdict domain—not silently credited as expected-result matches.
- Independently counted **631 unique cases**: 221 empty-context valid, 389 empty-context invalid, six context-domain negatives, fifteen verdict-unconstrained context cases, zero acceptable. The fixed totals and nonzero verdict buckets prevent an empty/all-skipped pass.
- All three JSON files are **byte-identical to the cited upstream revision**, and all README SHA-256 values match.
- Maximum message length is **47 bytes**; signature maxima are **2421/3310/4628 bytes**, public-key maxima **1313/1953/2593 bytes**. The 64-byte message buffer and global maximum-plus-one signature/public-key buffers are sufficient, including oversized encodings. Decode errors fail the test rather than truncate.
- Fixtures remain behind `@import("fixtures")`; embeddings are declarations in the existing fixtures module. No eager production fixture import or #66 regression found.
- The client-auth helpers use one ML-DSA signer/certificate pair, not a credential list permitting classical fallback. Both tests require an HTTP exchange after authentication. The 32 KiB output buffer accommodates the certificate/signature flight; signer and handshake cleanup ordering is sound, and borrowed credentials remain live.
- The pinned `ExpectCertificateVerify` performs **cryptographic verification**, even with explicit `sig_alg`. It calls `hashAndVerify` over the TLS 1.3 server CertificateVerify context and transcript hash; `Python_MLDSAKey` delegates to `dilithium-py`.
- A read-only, process-local negative control forcing that verifier to return false failed exactly at **“Signature verification failed”**. The shared helper’s `sig_alg=None` preserves existing behavior; all 23 OpenSSL-backed `test_tls13.py` tests passed.
- Readiness remains **Partial**, and the fixed-empty-context Wycheproof adaptation is documented honestly. These commits add no production parser/state-machine surface, so they do not require a new fuzz target.

**Verdict: accept with required fixes.**