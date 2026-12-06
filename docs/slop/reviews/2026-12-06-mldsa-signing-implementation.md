# ML-DSA signing implementation review

Reviewed `tls` 828ccc0, verification slices 3874f63/fe7afc0, and `crypto` c66089a against the local rules and design. Current checkout also contains the subsequent hybrid-policy/fuzz commits. No source files edited.

## Required fixes

### 1. P2 — New PEM decoding leaves private-key copies on the stack

**Evidence:** `src/signature.zig:334-337,355-356` introduces decoded `[8192]u8` buffers without zeroization. `fromPemAuto` decodes classical PKCS#8 keys too, before falling back to the backend. In contrast, `crypto/src/backend_native.zig:882-883` wipes its PEM decoding buffer.

**Why:** `PrivateKey.deinit` clears the owned ML-DSA seed, not the loader’s temporary copy. Automatic loading now creates an additional unwiped copy of classical private keys as well.

**Smallest fix:** Immediately `defer secureZero(u8, &buf)` after both buffer declarations. Separately audit the expanded secret in `crypto/src/backend_native.zig:317-323`; make the keypair mutable and explicitly wipe it after signing.

### 2. P2 — ML-DSA `pairsWith` bypasses the exact-certificate contract

**Evidence:** `src/signature.zig:491-506` calls `CertificateParser.parse` and compares only public-key bytes. That parser does not require the outer certificate to consume the supplied slice (`src/certificate_parser.zig:2471-2475`). The public contract explicitly requires exactly one certificate (`src/signature.zig:477-480`), and the existing trailing-byte test at `1061-1073` exercises only the provider/RSA branch.

**Why:** An ML-DSA leaf followed by garbage can pass pairing validation, unlike other key types. Comparing bytes alone also omits the SPKI algorithm identity check.

**Smallest fix:** Check the outer certificate envelope consumes the entire slice before parsing; require the matching ML-DSA `pub_key_algo` before comparing bytes. Extend the trailing-byte test to an ML-DSA credential and add a wrong-SPKI-algorithm control.

### 3. P2 — The new PKCS#8 parser accepts malformed identifiers and versions

**Evidence:** `src/signature.zig:229-249,254-280` checks only `.tag` for the outer sequence, version, AlgorithmIdentifier, OID, and private-key OCTET STRING. It never validates the version’s contents. Replacing `02 01 00` with `02 01 02` leaves every check satisfied; changing the outer sequence’s constructed bit is also accepted.

**Why:** This is a new independent private-key parser, not merely scheme inference. Its successful result currently does not establish the advertised PKCS#8 encoding contract. Existing tests cover a correct seed and a different parameter-set OID, not malformed envelopes.

**Smallest fix:** Validate complete ASN.1 identifiers and the supported version encoding; keep each child bounded to its enclosing element. Add negative tests for version, class/constructed bits, truncation, parameters, seed lengths, expanded form, and both form. Exercise both public DER entrypoints—not just the PEM wrappers.

### 4. P2 — ML-DSA surfaces are missing from relevant test/fuzz gates

**Evidence:**
- `src/certificate.zig:3460-3473` omits every ML-DSA scheme from the CertificateVerify fuzz selector and caps signatures at 1,024 bytes. Every valid ML-DSA signature exceeds that cap.
- No fuzz target exercises the new PKCS#8 parser.
- Native test roots omit the new scenario modules; `src/build/tests.zig:45-56` restricts socket interop to Ed25519. The installed native binary reports **no tests matched** for the new ML-DSA server-credential and required-client-auth scenarios.
- TLS loader tests at `src/signature.zig:587-632` cover successful PEM loading only for ML-DSA-65; `fromDerAuto` has no ML-DSA test.

**Why:** A green native suite does not establish the new native end-to-end paths. Existing CertificateVerify fuzz coverage cannot discover bugs in the newly added ML-DSA branch.

**Smallest fix:** Wire the ML-DSA scenarios and socket cases into the native gate; add table-driven DER/PEM loader coverage. Have `fuzz-engineer` extend the verifier selector, bounds, and valid corpus, and add a bounded seed-loader target.

### 5. P2 — Public and readiness documentation still contradicts the implementation

**Evidence:**
- `docs/content/_index.md:166-169` says certificate signature verification runs in-tree on every backend; ML-DSA now uses the linked implementation.
- `_index.md:21-24` and `PRODUCTION_READINESS.md:24-27` say a native server needs ECDSA or Ed25519, excluding the new ML-DSA option.
- `PRODUCTION_READINESS.md:83-85` calls ML-DSA the “only signature operation” performed inside the module, but RSA-PSS signing also uses the module.
- `PRODUCTION_READINESS.md:42` says approved-only ML-DSA configuration is unproven. The new in-memory tests have no approved-only skip and pass in that profile. A directly filtered approved-only run passed 10 ML-DSA tests, skipping only the two socket tests.

**Smallest fix:** Qualify the in-tree claims as classical verification, list ML-DSA credentials where appropriate, and change “only signature operation” to “only signature verification family.” Distinguish tested approved-only algorithm policy from **untested actual FIPS-provider configuration**. Keep the overall **Partial** status: its remaining external/conformance gaps are real.

## API, capabilities, and simplicity

- **The union is defensible.** `PrivateKey.Key` represents inline seed ownership versus a backend-owned handle without inventing heap state. Provider factories retain their `errdefer` cleanup; signing wrappers free their temporary provider resources. I found no escaping test-helper borrow in these new paths.
- Extending `crypto.sign` would make sense if it takes ownership of ML-DSA loading, scheme inference, pairing, and cleanup together. Adding just an ML-DSA handle while retaining the TLS parser would introduce another representation rather than simplify this slice.
- All newly added TLS function error sets are **explicit**. `parseMldsaPkcs8` could optionally narrow its return set to `error{InvalidEncoding}`; the existing broad loader aliases remain explicit.
- `withMldsaSchemes` is a small, appropriate comptime builder. Advertising **verification** capability must not require signing capability: a client can verify a scheme without holding such a credential. The credential loaders separately check `supportsSign`; all tested current backend rows sign successfully.
- Including ML-DSA in approved-only rows is consistent with the stated algorithm-policy contract: signing runs through the linked implementation. Header-backed capability discovery still does not establish runtime provider availability or validation.
- The 4,627-byte constant belongs in `signature.zig`, backed by the crypto parameter-set maximum. Both core signing buffers use it. I found no remaining production 512-byte signing scratch buffer; the stale signature-size assumption is in the fuzz target.
- The fixture wrappers preserve lazy imports for published packages. Optionally replace the three wrappers with one lazy fixture-namespace helper, matching the existing Ed25519 pattern.
- Optionally document ML-DSA nonce behavior beside `PrivateKey.nonce_mode`: native is deterministic; libcrypto signatures are hedged. The ML-DSA branch currently ignores that field, including `.deterministic`. Do not imply cross-backend byte reproducibility.

## Are the tests meaningful?

Yes, where actually selected. The insecure-anchor flags do **not** disable CertificateVerify verification. These are proposed mutations, **not mutations executed during this review**:

| Test | Mutation expected to make it red |
|---|---|
| Unit seed sign/verify, `signature.zig:587` | Sign an empty message instead of the supplied message. Verification against the independently issued leaf must fail. |
| In-memory server credential, `handshake_client_scenarios.zig:664` | Use the client CertificateVerify context in `signServerCertificateVerify`; client verification must fail. |
| Required client auth, `handshake_server_scenarios.zig:3684` | Use the server context in `signClientCertificateVerify`; server verification must fail. |
| OpenSSL `s_client`, `interop.zig:402` | Sign the wrong content in the server core; OpenSSL must reject it and no application response may succeed. |
| OpenSSL `s_server`, `interop.zig:358` | Verify ML-DSA CV using the wrong role context; the TLS client must reject the flight. |

The positive handshake tests would not detect a verifier changed to unconditional success; the tampered-signature unit controls serve that purpose. The server-credential in-memory test stops after the **client** connects (`handshake_client_scenarios.zig:701-707`), before the server consumes client Finished. Optionally complete that last leg and assert both endpoints connected; do not describe its current assertion as server-side completion.

## Validation and residual risks

Debug suites passed on OpenSSL, AWS-LC, BoringSSL, and native. OpenSSL approved-only passed. `just lint`, `git diff --check`, and `zig build --cache-poison=disallowed` passed. Zig 0.17 APIs were inspected with `zigdoc`.

No full `just ci`, release-mode matrix, fuzz campaign, mutation execution, or actual FIPS-provider run was performed. Parser and pairing findings above are static traces, not newly executed reproduction tests.

**Verdict: accept with required fixes.**