# ML-DSA signing slice: security review (2026-12-06)

Scope: tls 828ccc0 (`certificate: sign ML-DSA CertificateVerify (#245)`), read at
main 9064db9 (handshake_core lines are HEAD, +5 vs 828ccc0); crypto c66089a
(`mldsa: add the signing seam across four backends`). Read-only. Nothing built
or run. References: rfc9881 §6/§8, draft-ietf-tls-mldsa-06 §3.2,
docs/slop/plans/2026-12-05-mldsa-seam.md.

Verdict: **no critical or high findings.** Nothing accepts the wrong set or an
expanded/both-form key, reads out of bounds, or takes a backend fault as a
valid signature. Two medium findings (secret lifetime, unmet contract) follow.

## Medium

### M1. The PEM decode buffer keeps the private key on the stack, for every PKCS#8 key loaded through fromPemAuto
- Evidence: signature.zig:334-337 (`fromPem`, ML-DSA arm) and :355-367
  (`fromPemAuto`) decode the PEM body into `var buf: [8192]u8` and never wipe
  it. In `fromPemAuto` the decode runs **before** the algorithm sniff, so an
  EC scalar, an Ed25519 seed, or an RSA private key also lands in that buffer.
  The provider then re-decodes the PEM on its own, and tls's copy stays on the
  stack. A partial decode (`NoSpaceLeft`, bad padding) also leaves a prefix
  behind. This is a regression: before 828ccc0, a classical key loaded through
  `fromPemAuto` never passed through tls-owned memory. The nearby
  `fromEd25519Seed` (signature.zig:414-415) does wipe its DER staging buffer,
  so this breaks the module's own convention.
- Impact: residual private-key bytes stay in a stack region that later frames
  reuse. Disclosure is not demonstrated. The decode writes cannot be elided,
  because `sniffMldsaPkcs8` reads them.
- Fix: `defer secureZero(u8, &buf);` after each declaration.
- Validation: an asm trace in ReleaseFast showing the wipe covers the
  addresses the decode writes. If proof is wanted, a scoped `whitehat-hacker`
  task: secret lifetime, `PrivateKey.fromPemAuto`/`fromPem`, operator key
  input to stack residue.

### M2. `nonce_mode` is ignored for ML-DSA, and native always signs deterministically
- Evidence: in signature.zig:450-459 the `.mldsa` arm returns before
  `self.nonce_mode` is read. Item 5 of the plan
  (docs/slop/plans/2026-12-05-mldsa-seam.md:321) makes this an acceptance
  criterion: "`.deterministic` nonce mode returns
  `DeterministicNonceUnsupported`". No code or test does that. The
  `nonce_mode` doc (signature.zig:300-304) says a mode the scheme cannot
  honour "rejects that mode rather than silently signing" with the other mode.
  ML-DSA breaks that in both directions:
  - On libcrypto, `.deterministic` produces hedged signatures, so a caller
    seeding reproducible transcripts gets non-reproducible bytes without an
    error.
  - On native, the default `.random` produces deterministic signatures
    (backend_native.zig `mldsaSign`: `keys.sk.signer(null)`).
    FIPS 204 §3.4 and RFC 9881 §8 recommend hedged signing for fault and
    side-channel resistance.
- Impact: broken contract, unmet plan item. Security impact is native-only
  (dev-only, #199).
- Fix: in the `.mldsa` arm, return `error.DeterministicNonceUnsupported` when
  `nonce_mode == .deterministic`, or explicitly document and test the other
  behaviour. For native, pass 32 bytes from the backend entropy source as
  noise, or document deterministic native signing in the capability table.
- Validation: an ML-DSA key with `.deterministic` expects the chosen error;
  mutation-check it.

## Low

### L1. `flightBufferLen` assumes a 512-byte signature
- Evidence: handshake_core.zig:3759, `... + 4 + 2 + 1 + 2 + 512 + 52`.
  Commit 828ccc0 raised the signing buffers to
  `max_certificate_verify_signature_len` (4,627) at :1441 and :3475, but not
  this bound. For an ML-DSA credential it is short by up to 4,115 bytes.
- Impact: availability only. A caller that sizes the flight from this helper
  gets `BufferTooShort` on every ML-DSA handshake. `sendServerFlight` works on
  a staged copy (ServerHandshake.zig:790-806), so the failure leaves no state
  behind.
- Fix: use `signature.max_certificate_verify_signature_len` in place of 512.
- Validation: extend the "flightBufferLen bounds what sendFlight writes" test
  (handshake_core.zig:6498) with an ML-DSA-65 credential and a real signature.

### L2. Neither pairsWith nor CertificateVerify binds the ML-DSA scheme to the leaf's SPKI OID
- Evidence:
  - signature.zig:493-501 compares only `derived` with `parsed.pubKey()`. It
    does not check that `parsed.pub_key_algo` matches `key.set`, and it does
    not reject trailing bytes after the certificate. The doc at :481-484 says
    `InvalidCertificate` means "not exactly one DER-encoded X.509
    certificate", and the provider path rejects trailing bytes
    (backend_openssl.zig:957).
  - On the peer side, `verifyCertificateVerify` (certificate.zig:746) receives
    only the key bytes, through `LeafPublicKey` (handshake_core.zig:359-362).
    The leaf SPKI length is checked only when that certificate acts as an
    issuer (certificate_parser.zig:3482), not at parse time
    (certificate_parser.zig:2533-2547).
  - draft-ietf-tls-mldsa-06 §3.2 says the end-entity certificate "MUST use the
    corresponding AlgorithmIdentifier".
- Scenario: a mis-issued leaf whose OID is id-ML-DSA-87 but whose key is a
  1,312-byte ML-DSA-44 key verifies an `mldsa44` CertificateVerify. A client
  policy that offers only `mldsa87` is still protected, because the
  CertificateVerify scheme must be one it offered. In practice the distinct
  FIPS 204 lengths stand in for the binding.
- Fix: in pairsWith, require the `pub_key_algo` tag to match the set.
  Optionally retain the leaf's algorithm tag and check the CV scheme against it.
- Validation: a pairsWith test with an ML-DSA-65 key against a leaf carrying
  the right bytes under another OID.

### L3. Secret temporaries are never wiped (not traced in asm)
- Evidence:
  - signature.zig:282-295: `pairsWith` expands the full std `KeyPair` (s1, s2,
    t0, K) on **every** backend, including libcrypto builds.
  - backend_native.zig `mldsaSign` keeps `keys` and the `Signer` on the stack.
  - std/crypto/ml_dsa.zig contains no `secureZero` at all.
  - `.mldsa => |key|` by-value captures at signature.zig:452 and :493 may copy
    the seed.
  - The OpenSSL/AWS-LC/BoringSSL key frees are trusted to cleanse; that was
    not checked locally.
- Fix: capture by pointer (`|*key|`). Wipe the derived key pair in
  `deriveMldsaPublicKey` and in native `mldsaSign`
  (`defer secureZero(u8, mem.asBytes(&keys))`).
- Validation: an asm trace per the secret-lifetime rules. Separate owned
  fields from return temporaries and from std scratch memory.

### L4. Native ML-DSA signing and pairsWith need a deep stack
- Evidence: the plan measured `MLDSA87.PublicKey` at 68,192 B
  (plan:98). `newKeyFromSeed` returns a public key and a secret key that each
  embed the 56 KiB matrix A, so they total roughly 150 KiB before the
  finalize locals. This is estimated from the types; frames were not measured.
- Impact: a stack overflow (crash) when signing on a thread with a small
  stack, on native. pairsWith hits the same depth on every backend, but only
  at load time.
- Fix: document the stack need, or expand once and keep it. Validate by
  measuring the `mldsaSign` and `pairsWith` frames on mldsa87.

## Info

- I1. Stale trust-boundary comment at certificate.zig:562-571: "No libcrypto
  call is reachable from here, so a peer cannot exercise the C backend through
  a signature". `verifyMlDsa` (:599) now passes peer-controlled signatures to
  the provider's `EVP_DigestVerify` on libcrypto builds. Recon relies on this
  doc, so fix it.
- I2. The PKCS#8 parser is more lenient than strict DER:
  - It checks the tag number but ignores the class/pc bits on SEQUENCE,
    INTEGER, and OCTET STRING (signature.zig:230-264).
  - It does not check the version value.
  - It accepts non-minimal long-form lengths (certificate_parser.zig:3567).

  The input is operator-trusted and nothing is exploitable, but tls and
  OpenSSL may disagree on which inputs are valid keys.
- I3. Multi-block PEM: `fromPemAuto` now picks the first
  `-----BEGIN PRIVATE KEY-----` block when it is ML-DSA, while the provider
  picks the first private key block of any type. A file holding a
  `BEGIN EC PRIVATE KEY` block followed by an ML-DSA PKCS#8 block now loads the
  ML-DSA key. pairsWith catches the mismatch.
- I4. On AWS-LC, `supportsSign` checks only that the symbol exists
  (`EVP_PKEY_pqdsa_new_raw_private_key`). The local 5.5.0–5.12.0 headers say
  the function accepts a seed, but an older AWS-LC that takes only the
  expanded key would load the key and then return `LibcryptoFailed` on every
  handshake (internal_error). This fails closed.

## Checked, not findings
- Parameter-set pin: `parseMldsaPkcs8` sniffs the OID and requires
  `set == expected`. The test at signature.zig:622 covers it. A sniffed set is
  final in the auto loaders, so a parse failure returns `InvalidEncoding` and
  never falls back to the provider.
- Key forms: the expandedKey form (0x04) and the both form (0x30) are
  rejected by the class/pc/tag check. A constructed [0] is rejected. The seed
  must be exactly 32 bytes and must end the privateKey. Trailing attributes or
  a publicKey [1] are rejected. AlgorithmIdentifier parameters must be absent
  (:239).
- Bounds: `der.Element.parse` checks every index and end against `bytes.len`.
  `inner.slice.end - start` cannot underflow. Base64 into 8 KiB returns
  `NoSpaceLeft` rather than panicking. There is no narrow-type `len + N` in
  the new code (`usize + u8/u7` widens).
- Misclassification: SEC1 and PKCS#1 keys fail the sniff's
  AlgorithmIdentifier SEQUENCE/OID check and go to the provider unchanged.
- Fallback: if an ML-DSA-looking PEM fails tls's decode, the provider path
  gets it. OpenSSL `keyScheme` returns `UnsupportedKeyScheme` for an ML-DSA
  EVP_PKEY (backend_openssl.zig:926-936), and the errdefer frees it.
- Explicit-pin mismatch (a classical scheme with an ML-DSA PEM loaded by the
  provider) fails closed with `LibcryptoFailed` in the ECDSA, PSS, and Ed25519
  paths. That behaviour predates this commit.
- `sign()` rejects a scheme that disagrees with the key set (:453). Load
  failures and `InvalidEncoding` carry no key bytes.
- The server requires the client to have offered the signer scheme
  (handshake_core.zig:3450-3453, :3730-3731). The client checks
  CertificateRequest's offered schemes (:1413). A backend without signing
  rejects the key at load (`supportsSign`). Signing buffers are 4,627 bytes
  and leaf retention is 2,592 (:168).
- Chain `verifyMlDsa` (certificate_parser.zig:3468-3497) binds the issuer's
  `pub_key_algo` and both lengths. `LibcryptoFailed` maps to internal_error
  (alert.zig:317) and is not swallowed by anchor search
  (certificate.zig:303-306).
- Peer verdicts on libcrypto: only `EVP_DigestVerify == 1` passes, and 0 is a
  verify failure. Any 1,312/1,952/2,592-byte string loads as a raw ML-DSA
  public key, so a key-load failure is a real fault. A provider malloc failure
  that returns 0 is labelled decrypt_error, which still fails closed.
- Backends:
  - errq guards sit only in the outermost `mldsaSign`, and `digestSignOnce` is
    unguarded, as the nesting rule requires. Key and ctx are freed by defers
    inside the guard.
  - `digestSignOnce` requires `len == out.len`, and the facade slices `out` to
    the exact length first.
  - On native, `signer(null)` can only fail with `ContextTooLong`, so the
    `unreachable` holds.

Commands: read-only git/sed/grep over both repos, std, and Nix-store headers.
