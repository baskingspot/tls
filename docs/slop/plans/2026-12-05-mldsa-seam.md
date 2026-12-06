# ML-DSA authentication: verify seam, encoding, leaf buffer, slice order

Decision memo for #245. Agent note. No tracked file changed.

- Tree: `tls` at `9e44a8d`, clean. Crypto pin `47f47b3`.
- Host: aarch64-linux, Zig 0.17.0.
- Libraries run: OpenSSL 3.6.5 and 3.5.9, AWS-LC 5.11.0 and 5.5.0, BoringSSL 0.20261020.0.
- "Measured" means a command ran on this host today. "From memory" means no local text or header confirms it.

## What changes from the #245 reconnaissance comment

1. `EVP_PKEY_fromdata` plus `EVP_PKEY_verify` is the wrong call sequence. It does not exist on two backends and fails on the third. See Q3.
2. Native has an ML-DSA primitive. Zig 0.17.0 ships `std.crypto.sign.mldsa` with all three parameter sets. It verified OpenSSL signatures in a probe. See Q1.
3. RFC 9881 is the X.509 document. It does not define TLS CertificateVerify. The TLS rules are in draft-ietf-tls-mldsa. See Q3.
4. The approved-only caveat is not "the same as #183". ML-DSA verification through libcrypto runs inside the linked library. See Q6.

## Q1. Verification seam in baskingspot/crypto

### Decision

Add one stateless function. It takes raw FIPS 204 public-key bytes and a parameter set from tls. The dependency parses no DER. No key handle crosses the seam.

```zig
// src/mldsa_parameters.zig (next to mlkem_parameters.zig)
pub const ParameterSet = enum {
    mldsa44,
    mldsa65,
    mldsa87,

    pub const max_public_key_len = 2592;
    pub const max_signature_len = 4627;

    pub fn publicKeyLen(self: ParameterSet) u16; // 1312, 1952, 2592
    pub fn signatureLen(self: ParameterSet) u16; // 2420, 3309, 4627
};

// src/backend.zig, exported from root.zig as `crypto.mldsa`
pub const mldsa = struct {
    pub const ParameterSet = @import("mldsa_parameters.zig").ParameterSet;

    pub const VerifyError = error{
        InvalidEncoding,
        SignatureVerificationFailed,
        LibcryptoFailed,
    };

    /// Comptime-known. False when the selected headers lack the symbols.
    pub fn supports(parameter_set: ParameterSet) bool;

    /// FIPS 204 ML-DSA.Verify, pure mode, empty context string.
    pub fn verify(
        parameter_set: ParameterSet,
        public_key: []const u8,
        message: []const u8,
        signature: []const u8,
    ) VerifyError!void;
};
```

Error set, the same on every backend:

- `InvalidEncoding`: `public_key.len` or `signature.len` is not the exact length for the set. The facade checks this in Zig before any backend call.
- `SignatureVerificationFailed`: the algorithm returned false. A malformed signature of the correct length maps here on every backend, native included.
- `LibcryptoFailed`: the backend did not run the algorithm. Causes are allocation failure, an unsupported set, or a runtime library older than the headers.

No context parameter. TLS and X.509 both use the empty context, so a parameter that every caller sets to `""` encodes nothing.

Key handle lifecycle: the libcrypto body creates the `EVP_PKEY`, verifies, and frees it inside one call, between `errqEnter` and `errqExit`. A handle in `Client.Phase` is rejected. The phase union is copied by value, and AGENTS.md says the engine holds no heap state.

Per-backend body. Only the loader differs:

| Backend | Loader | Verify |
|---|---|---|
| OpenSSL | `EVP_PKEY_new_raw_public_key_ex(NULL, "ML-DSA-65", NULL, pk, len)` | `EVP_DigestVerifyInit(ctx, NULL, NULL, NULL, key)` then `EVP_DigestVerify` |
| AWS-LC | `EVP_PKEY_pqdsa_new_raw_public_key(NID_MLDSA65, pk, len)` | same |
| BoringSSL | `EVP_PKEY_from_raw_public_key(EVP_pkey_ml_dsa_65(), pk, len)` | same |
| native | `std.crypto.sign.mldsa.MLDSA65.PublicKey.fromBytes` | `Signature.fromBytes` then `sig.verify(msg, pk)` |

Native returns a real verification result for all three sets. It does not return `UnsupportedPrimitive`.

tls maps the errors to alerts it already has: `InvalidEncoding` to `decode_error`, `SignatureVerificationFailed` to `decrypt_error`, `LibcryptoFailed` to `internal_error`. `certificate.VerifyError` gains `LibcryptoFailed`.

### Why raw bytes and not SubjectPublicKeyInfo

- tls already holds raw bits. `Parsed.pubKey()` returns the BIT STRING contents, and the retained leaf is those bytes (`handshake_core.zig:942`).
- #183 exists so that libcrypto runs algorithms and tls parses. Raw fixed-length input keeps every DER parser on attacker bytes in Zig.
- Every 1952-byte string is a valid ML-DSA-65 public-key encoding. After the Zig length check, a loader failure is a backend fault, not a peer fault.
- The three raw-key constructors exist and work (measured). The three SubjectPublicKeyInfo parsers have three different shapes.
- RFC 9881 keys carry no parameters. The OID-to-set mapping is the only content of the AlgorithmIdentifier, and the parser owns OIDs.

### The one call that is Matt's

Verification on a libcrypto build goes through libcrypto. That revises the sentence at `certificate.zig:568`: "No libcrypto call is reachable from here." It also answers the question #183 left open about a backend verify path.

I pick libcrypto, for three reasons:

- AGENTS.md, Crypto: "Post-quantum support should come through provider-backed key exchange and signature mechanisms where the selected libcrypto-family backend supports them."
- The std verifier is heavy on the stack. `@sizeOf(MLDSA87.PublicKey)` is 68,192 bytes and `@sizeOf(MLDSA87.Verifier)` is 84,120 bytes, and the API passes both by value (measured sizes, frames not measured).
- It is the only signature operation that can run inside a validated library. See Q6.

The alternative is `std.crypto.sign.mldsa` on every backend. It needs no version floor and adds no libcrypto symbol. The seam above does not change if Matt prefers it. Only the body of three backends changes.

Symbol cost of the libcrypto choice: OpenSSL +2 (`EVP_DigestVerifyInit`, `EVP_DigestVerify`), AWS-LC +3, BoringSSL +5. The other calls are already linked for ML-KEM and RSA-PSS.

### Evidence

- `crypto/src/backend.zig:288`: `sign` has key load and sign only.
- `crypto/src/backend_native.zig:212,227`: `ed25519.verify` already has this shape and the two-member error set.
- `crypto/src/backend_openssl.zig:133`: `EVP_PKEY_new_raw_public_key_ex` is already used for ML-KEM.
- `zig/lib/zig/std/crypto.zig:201` and `std/crypto/ml_dsa.zig` (3599 lines).
- Probe: Zig std verified an OpenSSL 3.6.5 signature for each of the three sets and rejected a flipped message bit.

## Q2. Backend capability matrix and version floors

### Decision

All four backends in this devshell can verify ML-DSA-44, 65, and 87. BoringSSL has ML-DSA today, through EVP and through `mldsa.h`.

| Backend | Devshell | ML-DSA through EVP_PKEY | `EVP_PKEY_fromdata` | Require |
|---|---|---|---|---|
| OpenSSL | 3.6.5 | Yes. `EVP_PKEY_ML_DSA_44/65/87`, `evp.h:86-88` | Present, not needed | 3.5.0 |
| AWS-LC | 5.11.0 | Yes, as `EVP_PKEY_PQDSA` plus `NID_MLDSA44/65/87`. No `EVP_PKEY_ML_DSA_*` | Absent | 5.5.0 |
| BoringSSL | 0.20261020.0, API 44 | Yes. `EVP_pkey_ml_dsa_44/65/87`, `evp.h:198-200` | Absent | 0.20261020.0 |
| native | Zig 0.17.0 | `std.crypto.sign.mldsa` | n/a | Zig 0.17.0 |

The build gates on symbols, not version numbers, the way `c_openssl.zig` already detects the family:

- OpenSSL: `@hasDecl(c, "EVP_PKEY_ML_DSA_65")`
- AWS-LC: `@hasDecl(c, "EVP_PKEY_pqdsa_new_raw_public_key")`
- BoringSSL: `@hasDecl(c, "EVP_pkey_ml_dsa_65")`

Capability table rule: do both. tls advertises an ML-DSA scheme only when `crypto.mldsa.supports(set)` is true at comptime. If a peer uses a scheme that tls did not advertise, the existing checks reject it: `UnsupportedSignatureScheme` for CertificateVerify, `CertificateSignatureAlgorithmRejected` for a chain. A comptime assert ties the tls table to `supports`, like the existing "primitive availability follows the active provider" test.

### Evidence

Greps:

```
grep -rniE "ml[-_]?dsa" $OPENSSL_DEV/include/openssl
grep -rniE "ml[-_]?dsa|pqdsa" $AWSLC_DEV/include/openssl
grep -rniE "ml[-_]?dsa" $BORINGSSL_DEV/include/openssl
grep -nE "EVP_PKEY_new_raw_public_key_ex|EVP_PKEY_verify_message_init|int EVP_DigestVerify\(" $OPENSSL_DEV/include/openssl/evp.h
grep -cE "EVP_PKEY_fromdata" $AWSLC_DEV/include/openssl/evp.h $BORINGSSL_DEV/include/openssl/evp.h   # 0 and 0
```

Hits that settle it:

- OpenSSL 3.6.5: `evp.h:86-88`, `evp.h:865`, `evp.h:1929`, `obj_mac.h:3457-3470`.
- AWS-LC 5.11.0: `evp.h:177`, `evp.h:389`, `evp.h:1035`, `nid.h:4295,4300,4305`, `base.h:68`.
- BoringSSL: `evp.h:125-127`, `evp.h:185-200`, `evp.h:443`, `evp.h:580`, `mldsa.h:70,74,220,224,367,371`, `base.h:76`.
- Older store paths: OpenSSL 3.5.8 and 3.5.9 headers have the three `EVP_PKEY_ML_DSA_*` macros. AWS-LC 5.5.0 has `EVP_PKEY_pqdsa_new_raw_public_key` at `evp.h:1026`.

Runtime probe, one C file built against each library. It loads the raw key from an OpenSSL-made SubjectPublicKeyInfo and verifies an OpenSSL-made signature:

| Library | 44 / 65 / 87 good | flipped signature | flipped message | short signature | short key | wrong set |
|---|---|---|---|---|---|---|
| OpenSSL 3.6.5 | 1 / 1 / 1 | 0 | 0 | 0 | rejected | rejected |
| OpenSSL 3.5.9 | 1 / 1 / 1 | 0 | 0 | 0 | rejected | rejected |
| AWS-LC 5.11.0 | 1 / 1 / 1 | 0 | 0 | 0 | rejected | rejected |
| AWS-LC 5.5.0 | 1 / 1 / 1 | 0 | 0 | 0 | rejected | rejected |
| BoringSSL 0.20261020.0 | 1 / 1 / 1 | 0 | 0 | 0 | rejected | rejected |

### Not verified

- OpenSSL 3.5.0 as the first release with ML-DSA is from memory. No 3.4 header is in the store to show absence. 3.5.9 is the lowest version that ran.
- AWS-LC had this API before 5.5.0, from memory. 5.5.0 is the lowest version that ran, so it is the floor I can defend.
- BoringSSL has one version in the store. I do not know which API version added `EVP_pkey_ml_dsa_*`.
- OpenSSL 3.0 through 3.6 share `libcrypto.so.3`. A binary built on 3.6 headers and run on a 3.4 library advertises ML-DSA and then fails each handshake with `LibcryptoFailed`. It fails closed. ML-KEM has the same exposure today (`backend_openssl.zig:111`). tls does no runtime probe by policy.

## Q3. What exactly is signed

### Decision

Pure ML-DSA, not HashML-DSA, with an empty FIPS 204 context string. This holds for CertificateVerify and for certificate signatures. No TLS case uses a non-empty FIPS 204 context.

- CertificateVerify message: 64 bytes of 0x20, then `"TLS 1.3, server CertificateVerify"` or the client string, then 0x00, then the transcript hash. That is 130 bytes for SHA-256 suites and 146 for SHA-384. `verifySignature` (`certificate.zig:755`) already builds it. The ML-DSA arm passes it unchanged.
- Certificate signature message: the DER TBSCertificate.
- Two things are called "context string". The TLS one is inside the message. The FIPS 204 one is empty.

EVP sequence, the same on OpenSSL, AWS-LC, and BoringSSL:

```
EVP_MD_CTX_new
EVP_DigestVerifyInit(ctx, NULL, NULL, NULL, pkey)      // md is NULL
EVP_DigestVerify(ctx, sig, sig_len, msg, msg_len)      // one shot: 1 ok, 0 bad, <0 fault
EVP_MD_CTX_free
```

Do not call `EVP_PKEY_CTX_set1_signature_context_string`. The default is empty. Do not use `EVP_DigestVerifyUpdate` and `Final`. Measured: `EVP_DigestVerifyUpdate` returns 0 for an ML-DSA key on all three libraries.

Do not use `EVP_PKEY_verify`:

- AWS-LC: it takes the 64-byte external mu, not the message (`evp.h:599-604`). Measured: it returns 0 for a valid signature over the message.
- OpenSSL: `EVP_PKEY_verify_init` fails for an ML-DSA key (measured on 3.6.5 and 3.5.9). The working form is `EVP_PKEY_verify_message_init`, which the other two do not have.
- BoringSSL: measured, returns 0.

### Evidence

- Measured: `openssl pkeyutl -sign` output over a 146-byte CertificateVerify-shaped message verifies with the sequence above on all three libraries, and with Zig std, with no context set.
- Measured: the signature BIT STRING of an OpenSSL self-signed certificate verifies over the extracted TBSCertificate with the same sequence, for all three sets, on all three libraries.
- Measured: `openssl s_server` and `s_client` 3.6.5 complete TLS 1.3 with an ML-DSA-65 certificate. `s_client` prints `Peer signature type: mldsa65`.
- `docs/research/rfcs/rfc8446-tls13.txt:3823`, §4.4.3, for the message layout.
- Code points 0x0904, 0x0905, 0x0906: AWS-LC `ssl.h:1191-1193`, BoringSSL `ssl.h:1239-1241`.

### Not verified

- RFC 9881 is not in `docs/research/rfcs/`. That directory holds 5869, 7748, 8032, 8439, 8446, 8448, and 10024. `rfc10024-pq-t-hybrid-kex.txt` has no ML-DSA text.
- RFC 9881 is the LAMPS X.509 document. BoringSSL `evp.h:185` cites it for key encoding. From memory: §3 specifies pure ML-DSA with the empty context for certificates, and §8.3 explains why HashML-DSA is excluded.
- The TLS rules are in draft-ietf-tls-mldsa. `docs/slop/reviews/2026-12-05-pqc-evidence.md:82` cites revision 06. From memory: it requires the empty FIPS 204 context, binds each scheme to the same-named key OID, and forbids the schemes in TLS 1.2. I do not know if it has an RFC number. The #245 text that says "RFC 9881 TLS schemes" must cite the draft instead.
- Add both documents to `docs/research/rfcs/` before a test cites a section of either.

## Q4. X.509 encoding

### Decision

One encoding for public keys and one for signatures. The parser accepts nothing else.

| | ML-DSA-44 | ML-DSA-65 | ML-DSA-87 |
|---|---|---|---|
| OID | 2.16.840.1.101.3.4.3.17 | 2.16.840.1.101.3.4.3.18 | 2.16.840.1.101.3.4.3.19 |
| OID content bytes | `60 86 48 01 65 03 04 03 11` | `60 86 48 01 65 03 04 03 12` | `60 86 48 01 65 03 04 03 13` |
| AlgorithmIdentifier | `30 0B 06 09 … 11` | `30 0B 06 09 … 12` | `30 0B 06 09 … 13` |
| Public key | 1312 | 1952 | 2592 |
| Signature | 2420 | 3309 | 4627 |
| SubjectPublicKeyInfo DER | 1334 | 1974 | 2614 |
| Self-signed certificate DER | 3977 | 5506 | 7464 |
| TLS SignatureScheme | 0x0904 | 0x0905 | 0x0906 |

- SubjectPublicKeyInfo: the AlgorithmIdentifier is the OID alone. Parameters are absent, not NULL. The BIT STRING has zero unused bits and holds the raw FIPS 204 public key. No seed, no OCTET STRING wrapper.
- Signature: the same OID with parameters absent. The BIT STRING holds the raw signature at its fixed length.
- The same OID names the key type and the signature algorithm. It goes in both `AlgorithmCategory.map` and `Algorithm.map`.
- Reject the HashML-DSA OIDs (`…3.4.3.32` to `.34`) and the pre-standard Dilithium OIDs. They stay `CertificateHasUnrecognizedObjectId`.
- The private key has three encodings: seed, expanded, and both. That is a key-loader concern for the signer, not a parser concern. See slice 5.

Parser work in `certificate_parser.zig`:

- `PubKeyAlgo` gains `ml_dsa: mldsa.ParameterSet`. At parse, require parameters absent and `pub_key.len == set.publicKeyLen()`.
- `Algorithm` gains three tags. `parseSignatureAlgorithmIdentifier` returns at line 3043 without a look at trailing parameters. The ML-DSA tags must require `algo_elem.slice.end == sig_algo.slice.end`.
- `Parsed.verify` gains one arm. It requires the issuer key to be `.ml_dsa` with the same set, then calls `crypto.mldsa.verify`.
- `certificate_policy.certificateSignatureScheme` maps the three tags to the three schemes.

### Evidence

- BoringSSL `nid.h:5491,5497,5503` gives the encoded OID bytes. OpenSSL `obj_mac.h:3460,3465,3470` gives `OBJ_sigAlgs,17L/18L/19L`.
- Measured: `openssl asn1parse` on the generated ML-DSA-65 key shows `SEQUENCE(11) { OBJECT ML-DSA-65 }` then `BIT STRING(1953)`. The hex starts `30 82 07 B2 30 0B 06 09 60 86 48 01 65 03 04 03 12 03 82 07 A1 00`.
- Measured: the certificate signature algorithm is `30 0B 06 09 60 86 48 01 65 03 04 03 12` and the signature BIT STRING is 3310 bytes.
- Sizes agree in three places: BoringSSL `mldsa.h`, Zig std `encoded_length`, and OpenSSL output.

### Not verified

- RFC 9881 section numbers are from memory: §2 identifiers, §4 public keys, §5 key usage, §6 private keys.
- From memory, §5 forbids `keyEncipherment`, `dataEncipherment`, `keyAgreement`, `encipherOnly`, and `decipherOnly` on an ML-DSA certificate. Confirm against the text before the parser enforces it.
- Adjacent, not in scope: the Ed25519 arms have the same parameters-absent rule in RFC 8410 and the parser does not enforce it today.

## Q5. The leaf-key buffer

### Decision

Grow `crypto_max_pub_key` from 1024 to 2592, in its own commit. Define it as `crypto.mldsa.ParameterSet.max_public_key_len`. Delete the two copies of the number (`ClientHandshake.zig:309`, `handshake_server_scenarios.zig:79`) and import the constant.

Do not add an arena. An arena is caller storage under another name, and `src/` has no allocator.

Measured on the OpenSSL lane with `@compileLog` in a scratch copy of the tree:

| Type | 1024 | 2592 | Delta |
|---|---|---|---|
| `ServerHandshake` | 19,600 | 21,168 | +1,568 (+8%) |
| `ClientHandshake` | 3,448 | 5,016 | +1,568 (+45%) |
| `handshake_core.Server` | 2,760 | 4,328 | +1,568 |
| `handshake_core.Client` | 2,632 | 4,200 | +1,568 |
| `EstablishedSession` | 808 | 808 | 0 |
| `Suite` | 616 | 616 | 0 |

The #138 test (`handshake_server_scenarios.zig:5802-5807`): raise `.server` by 1,568 on each lane. OpenSSL goes 19,640 to 21,208. AWS-LC goes 21,360 to 22,928. BoringSSL goes 21,320 to 22,888. `.established` and `.suite` do not move. The published per-live-connection number for a server is `EstablishedSession`, and it is unchanged.

Costs to accept with open eyes:

- The client has no `extractEstablished`. A client connection carries the buffer for its whole life. That is true today for 1,024 bytes.
- The two `CertificateKeyTooLarge` tests use the `key_capacity` fixture, whose key is just over 1,024 bytes. They need a key over 2,592 bytes, which means an RSA modulus near 20,700 bits.
- `signature_buffer: [512]u8` at `handshake_core.zig:1427` and `:3442` is a stack buffer for the signer. It must be 4,627 for the signing slice. It is not struct size.
- A full ML-DSA-87 chain does not fit one record. The caller must supply reassembly storage. `recommended_handshake_storage` is 64 KiB, and eight ML-DSA-87 certificates are about 60 KB.

### The better end state, as a separate issue

The verify-phase variant is already the largest member of both phase unions by a wide margin:

| Union | Verify-phase variant | Next largest |
|---|---|---|
| `Client.Phase` | 1,176 | 144 |
| `Server.Phase` | 1,160 | 368 |

Hold the leaf key in caller storage and the client core drops by about 1,032 bytes with no ML-DSA cost at all. The tree has the pattern: `usePeerShareStorage` (`handshake_core.zig:2279`) does this for ML-KEM shares, and `client_auth.certificate_storage` (`:1980`) already retains the client leaf DER. It also makes the too-large test trivial, because the test supplies small storage.

I do not put it in the ML-DSA work. It changes `Config` on both adapters and the C ABI, and it needs its own review. File it with the table above.

## Q6. Policy and slice order

### Decision: verify before sign, chain first

- The first slice to land is chain verification. It is the smallest piece that is true by itself. The client sends `signature_algorithms_cert` from a separate list (`client_hello.zig:24,420`), so tls can advertise ML-DSA for chains without a claim about CertificateVerify.
- CertificateVerify alone is not a slice. A private-PKI ML-DSA leaf comes from an ML-DSA issuer, so it cannot complete a handshake without chain verification.
- The first slice worth a changelog line is both together on the verify side: a tls client completes a handshake with a peer that holds a pure ML-DSA chain. OpenSSL 3.6.5 `s_server` is a ground-truth peer for that today.
- Signing comes after. Nothing can be advertised before verification exists, and signing has loader differences per backend.

### Decision: approved-only advertises ML-DSA

Yes, on OpenSSL and AWS-LC, in the same change that rewrites the readiness text.

- FIPS 204 is approved. An approved-mode peer accepts ML-DSA. That is what the flag promises: negotiation that such a peer accepts.
- With the Q1 seam, ML-DSA signing and verification call into the linked library. It is the first signature verification that does. The #183 caveat applies to ECDSA, RSA, and Ed25519, not to ML-DSA.
- `PRODUCTION_READINESS.md` must say exactly that split, and keep "no FIPS 140-3 claim". The transcript hash on OpenSSL, the key schedule, and all randomness still run outside the module.
- If Matt picks std verification instead, the answer stays yes for the same reason ECDSA is in the approved row today, and the caveat text stays as it is.
- Not verified: the validation status of ML-DSA in any FIPS build of OpenSSL or AWS-LC. tls makes no claim about the linked library, so the policy does not depend on it.

## Slice order

1. **crypto: `mldsa.ParameterSet`, `mldsa.supports`, `mldsa.verify` on four backends.** Accepted when ML-DSA verify vectors for all three sets and one OpenSSL-signed fixture pass on native, OpenSSL, AWS-LC, and BoringSSL, each tamper case returns the named error, and the libcrypto error queue is unchanged after a failure.
2. **tls: scheme IDs, parser OIDs, chain verification, `signature_algorithms_cert`.** Accepted when an OpenSSL-issued chain with ML-DSA-65 issuers over an ECDSA leaf anchors and verifies, a flipped TBSCertificate bit fails with `CertificateSignatureInvalid`, and NULL parameters, a 1,951-byte key, and a HashML-DSA OID each fail to parse.
3. **tls: leaf buffer to 2,592.** Accepted when the #138 test passes with `.server` raised by exactly 1,568 per lane and the other two ceilings unchanged, and both `CertificateKeyTooLarge` tests pass against a key larger than 2,592 bytes.
4. **tls: CertificateVerify verification, `signature_algorithms`.** Accepted when a tls client completes a handshake against `openssl s_server` with pure ML-DSA-65 and ML-DSA-87 chains, a tampered signature gives `decrypt_error`, an `mldsa65` signature against an ML-DSA-87 or ECDSA leaf is rejected, and the test goes red on `UnsupportedSignatureScheme` when the arm is reverted.
5. **crypto and tls: signing with an ML-DSA credential.** Accepted when a tls server with a seed-form ML-DSA-65 key completes a handshake against `openssl s_client` on each libcrypto backend and against a tls client, and `.deterministic` nonce mode returns `DeterministicNonceUnsupported`.
6. **tls: approved-only rows and the readiness text.** Accepted when an approved-only build on OpenSSL and on AWS-LC advertises the three schemes in both extensions, `assertApprovedSubset` holds, and `PRODUCTION_READINESS.md` states which signature operations run in the linked library.

Notes for slice 4: `LeafPublicKey` must also retain the key algorithm, and the ML-DSA arm must check it against the scheme. One byte fits in the existing padding. Today the retained key carries no type.

Notes for slice 5, all measured on the devshell libraries:

- `EVP_PKEY_id` returns -1 for an ML-DSA key on OpenSSL. `keyScheme` (`backend_openssl.zig:757`) must use `EVP_PKEY_is_a`. AWS-LC returns `EVP_PKEY_PQDSA` (993) and needs `EVP_PKEY_pqdsa_get_type`. BoringSSL returns `EVP_PKEY_ML_DSA_65` (968).
- `signatureSign` uses `EVP_DigestSignUpdate` and `Final` (`:871,:878`). ML-DSA needs one-shot `EVP_DigestSign` with a NULL digest. That call signs and self-verifies on all three. The streaming verify call fails on all three. I did not run the streaming sign call.
- BoringSSL loads only the seed form of the private key. The OpenSSL default output is the "both" form, 4,098 bytes for ML-DSA-65, and `d2i_AutoPrivateKey` rejects it on BoringSSL. The seed form is 54 bytes and loads on all three. Fixtures and docs must use `-provparam ml-dsa.output_formats=seed-only`.
- Native can sign from a seed with std. Leave native verify-only until a consumer asks.

## Probes

Scratch files were in `/tmp/mldsa-probe` and `/tmp/tls-size`. They are not evidence of record. Slice 1 must commit its own vectors.

- Keys, certificates, signatures: `openssl genpkey -algorithm ML-DSA-{44,65,87}`, `openssl req -x509`, `openssl pkeyutl -sign`.
- `probe.c`: raw-key load plus `EVP_DigestVerify` and `EVP_PKEY_verify`, built once per library with `cc -I<dev>/include -L<lib> -lcrypto`.
- `stream.c`: `EVP_DigestVerifyInit`, `Update`, `Final` on an ML-DSA-65 key.
- `sign_probe.c`: `d2i_AutoPrivateKey`, `EVP_PKEY_id`, one-shot `EVP_DigestSign`.
- `std_probe.zig`: `zig test`, std verification of the OpenSSL signatures plus `@sizeOf` of the std types.
- Size probe: a copy of the tree with a `@compileLog` block in `src/root.zig`, `zig build test -Dcrypto=openssl`, with `crypto_max_pub_key` at 1024 and at 2592.

Not run: Wycheproof or ACVP vectors, the AWS-LC and BoringSSL lanes for struct sizes, any stack-frame measurement, macOS.

## Signing loader probe (2026-12-06)

Corrections to the slice-5 notes above, measured after slices 1-4 landed
(crypto `b718b53`, tls `3874f63`, `fe7afc0`). Each probe loaded the committed
fixture seed (`/tmp/mldsa-fixtures/seed.bin`, 32 bytes) and signed
`"baskingspot probe"`; each signature verified against the fixture SPKI with
`d2i_PUBKEY` + one-shot `EVP_DigestVerify`.

| Backend | Loader | Result |
|---|---|---|
| OpenSSL 3.6.5 | `EVP_PKEY_CTX_new_from_name(NULL,"ML-DSA-65",NULL)` + `EVP_PKEY_fromdata_init` + `EVP_PKEY_fromdata(..., EVP_PKEY_KEYPAIR, {OSSL_PKEY_PARAM_ML_DSA_SEED = seed, 32})` | loads, sign one-shot 3309, verifies |
| AWS-LC 5.11.0 | `EVP_PKEY_pqdsa_new_raw_private_key(NID_MLDSA65, seed, 32)` | loads, sign one-shot 3309, verifies |
| BoringSSL 0.20261020.0 | `EVP_PKEY_from_private_seed(EVP_pkey_ml_dsa_65(), seed, 32)` | loads, sign one-shot 3309, verifies |
| native | `std.crypto.sign.mldsa.MLDSA65.SecretKey.fromBytes(seed)` + `signer(noise)` | API exists; not probed |

The earlier "do not use `EVP_PKEY_fromdata`" line holds for verification only.
OpenSSL's raw-private-key API rejects a 32-byte seed with "invalid key length"
(the provider expects the expanded sk there), so `fromdata` with the seed
parameter is the OpenSSL signing loader. BoringSSL documents the seed form as
`EVP_PKEY_from_private_seed`, explicitly not `from_raw_private_key`.

Signing is one-shot on every backend: `EVP_DigestSignInit(ctx, NULL, NULL,
NULL, key)` then `EVP_DigestSign(ctx, sig, &len, msg, msglen)`. Signature
lengths are the FIPS 204 sizes (3309 for 65).

Open: whether the crypto seam should take the 32-byte seed or a parsed key.
The tls side already parses PKCS#8 for Ed25519 and extracts the seed, so the
seed is the shape that keeps DER out of the crypto dep. Open: hedged vs
deterministic signing per backend, and whether native takes an explicit noise
argument or draws entropy.
