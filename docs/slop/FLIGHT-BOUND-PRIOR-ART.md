# The handshake flight bound: what other TLS stacks size against

Research note, 2026-12-09. Question: should `Server.flightBufferLen` bound the
CertificateVerify by the credential's own signature scheme instead of
`signature.max_certificate_verify_signature_len` (ML-DSA-87, 4,627 bytes)?

## The short answer

No, not yet. Three findings, and only the first one is what the task expected.

1. **The receive side is a constant in every implementation.** OpenSSL, rustls,
   Go, BoringSSL, mbedTLS, and wolfSSL all bound a *received* handshake message
   or flight with a protocol or policy constant. Not one derives it from a
   signature scheme. Keeping the global maximum on the receive side is the
   prior art, not a compromise.
2. **The send side derives from the key, never from the scheme.** Every
   implementation that sizes a signature buffer at all asks the key it is about
   to sign with: `EVP_PKEY_size`, `EVP_DigestSign(ctx, NULL, ...)`,
   `modulus_len()`, `pub.Size()`, `wc_RsaEncryptSize`. The scheme alone cannot
   answer for RSA, where the signature length is the modulus length. `tls`'s
   `Signer` carries no such number and `crypto` exposes no accessor, so a
   scheme-derived bound would be exact for four families and undefined for the
   fifth.
3. **The one fixed-buffer stack in the sample states the trade-off in its own
   source.** wolfSSL sizes its static signature buffer to the largest enabled
   algorithm and only sizes from the key when it is allowed to allocate. `tls`
   never allocates: the caller declares the buffer, which puts
   `flightBufferLen` on the static side of that line.

So the change is supported in principle and blocked on an input, not on taste.
The unblocking change is small but it is not a formula edit, and it is not in
this repo.

## The table

Revisions read: rustls 0.23.48 from crates.io; Go from `go1.27.4`;
BoringSSL `f4fa657fc07c`; OpenSSL `6d005dd9e392`; mbedTLS `ae4c2b2532fe`;
wolfSSL and quinn at their `master`/`main` heads on 2026-12-09.

| | bound on a received CertificateVerify or flight | how a sent signature is sized | credential-derived? |
|---|---|---|---|
| **rustls** 0.23.48 | `MAX_WIRE_SIZE` = `MAX_PAYLOAD` (16,384 + 2,048) + header (`src/msgs/message/mod.rs:258,262`); while reassembling a handshake message the cap rises to `MAX_HANDSHAKE_SIZE = 0xffff` (`src/msgs/deframer/buffers.rs:218`, used at `:229-232`) | `Signer::sign -> Vec<u8>` (`src/crypto/signer.rs:84`); the RSA signer allocates `key.public().modulus_len()` (`src/crypto/ring/sign.rs:177-178`) | send: the key. receive: no |
| **Go** 1.27.4 | `maxHandshake = 65536`, `maxHandshakeCertificateMsg = 262144`, enforced per message type in `readHandshake` (`src/crypto/tls/common.go:71-72`, `src/crypto/tls/conn.go:1099-1113`) | `crypto.Signer.Sign` returns `[]byte`. Nothing is reserved | send: nothing is reserved. receive: no |
| **BoringSSL** `f4fa657f` | `ssl_max_handshake_message_len` is 16,384, or `ssl->max_cert_list` (default `SSL_MAX_CERT_LIST_DEFAULT (1024 * 100)`) when a peer chain is expected (`ssl/handshake.cc:135-147`, `include/openssl/ssl.h:5399`) | `max_sig_len = EVP_PKEY_size(hs->credential->pubkey)` (`ssl/tls13_both.cc:627`), `CBB_reserve` at `:631`, trimmed by `CBB_did_write` at `:650` | **send: yes.** receive: no |
| **OpenSSL** `6d005dd9` | `CERTIFICATE_VERIFY_MAX_LENGTH 65539` (`ssl/statem/statem_local.h:45`) selected per message type in `ossl_statem_client_max_message_size` (`ssl/statem/statem_clnt.c:1193-1213`) | `EVP_DigestSign(mctx, NULL, &siglen, ...)` then `OPENSSL_malloc(siglen)` (`ssl/statem/statem_lib.c:392-396`), copied into the packet at `:414` | **send: yes.** receive: no |
| **mbedTLS** `ae4c2b25` | one record: `MBEDTLS_SSL_OUT_BUFFER_LEN` = 13 + overhead + `MBEDTLS_SSL_OUT_CONTENT_LEN` (`library/ssl_misc.h:393-397`) | signs into the room left in that buffer, `mbedtls_pk_sign_ext(..., p + 4, end - (p + 4), &signature_len)` (`library/ssl_tls13_generic.c:1008-1010`); on failure it tries the next scheme and then sends HandshakeFailure (`:1015-1032`) | no |
| **wolfSSL** master | `MAX_HANDSHAKE_SZ = MAX_CERTIFICATE_SZ`, from `MAX_CERT_WIRE_SZ` and `MAX_CERT_MSG_DEPTH` (`wolfssl/internal.h:2243-2253`) | `MAX_ENCODED_SIG_SZ` = 51,200 with SLH-DSA, **5,120 with Falcon or ML-DSA**, else the classic max (`wolfssl/wolfcrypt/types.h:2811-2821`); key-derived `GetSignatureBufferSz` only where it can allocate (`wolfcrypt/src/asn.c:33876-33898`) | static: no. heap: yes |
| **quinn** `63bec6e6` | none. `write_handshake(&mut self, buf: &mut Vec<u8>)` (`quinn-proto/src/crypto/rustls.rs:154`) | rustls's | no bound to derive |

## What each one is actually doing

**OpenSSL** is the clearest statement of the receive rule. `65539` is not an
algorithm's size; it is the largest a `CertificateVerify` can be at all,
computed in commit `c6d14bfd5f16` (PR #20486) as "2 bytes for the algorithm
identifier + 2 bytes of signature length + 65535 bytes of signature". The
signature field's own two-byte length prefix is the ceiling. That is a wire
format fact, available to a peer before any credential is chosen. It is the
same shape as `tls` taking 4,627 from the largest scheme it will ever name,
only looser.

**rustls** reserves nothing on either side, because both are `Vec`. Where it
does put a number on a signature it is the key's:
`self.key.public().modulus_len()` for RSA, a `Vec` from `crypto.Signer`
otherwise.

**Go** is the closest in spirit to this repo's `Credentials.required`:
`signatureSchemesForPublicKey` walks the key's *type* and, for RSA, filters on
`pub.Size()` (`src/crypto/tls/auth.go:208-256`). It uses that set to choose a
scheme, never to size a buffer, because there is no buffer to size.

**BoringSSL** is the pattern to copy if there is ever a copy to make. One line
takes the credential's own key size, `CBB_reserve` opens exactly that much room
in the flight, and `CBB_did_write` gives back what was not used.

**mbedTLS** shows what a fixed buffer does without a key size: it hands the
signer whatever room the record has left and treats "did not fit" as "try
another algorithm, then fail". It has no per-credential number at all.

**wolfSSL** is the decisive one, because it has both halves and says which goes
where. `wolfcrypt/src/asn.c:32178-32181`:

> Sizing the signature buffer from the key (rather than the worst-case
> `MAX_ENCODED_SIG_SZ`) avoids allocating tens of KB for classic keys in builds
> that merely enable a PQC algorithm, and is required for LMS/XMSS whose
> parameter-dependent signatures can exceed `MAX_ENCODED_SIG_SZ`.

That is this issue, in another project's words, down to the tens of kilobytes.
Then `:33876-33898` shows where it applies:

```c
maxSigSz = GetSignatureBufferSz(rsaKey, ...);
#ifndef WOLFSSL_NO_MALLOC
    certSignCtx->sig = (byte*)XMALLOC((word32)maxSigSz, ...);
#else
    /* Without dynamic memory the signature buffer is a fixed
     * WOLFSSL_MAX_SIG_SZ array in CertSignCtx. */
    if ((word32)maxSigSz > WOLFSSL_MAX_SIG_SZ) { ... return BUFFER_E; }
#endif
```

The key-derived path exists only when it can allocate. The static path is
`WOLFSSL_MAX_SIG_SZ`, which `wolfssl/wolfcrypt/types.h:2882-2890` documents as
"the largest signature any enabled algorithm can produce", overridable at build
time "to shrink builds that only sign with classic/compact algorithms".

`tls` is the `WOLFSSL_NO_MALLOC` case by construction. The engine allocates
nothing; `flightBufferLen` exists precisely so the caller can declare the
buffer once. And the mechanism wolfSSL uses to shrink it is a build-time switch
over which algorithms a build signs with, which is the closest thing in the
sample to passing a credential into the sizer.

## What this repo has, and what a change needs

`flightBufferLen` (`src/handshake_core.zig:3771-3792`) adds the CertificateVerify
as `4 + 2 + 2 + signature.max_certificate_verify_signature_len`, and
`max_certificate_verify_signature_len` is
`mldsa.ParameterSet.max_signature_len` (`src/signature.zig:184-185`), 4,627.

Two facts about the inputs, both checked rather than assumed:

- `Credentials.required` is **not** the credential's signing schemes. It is
  `chain.requiredSignatureSchemes()` (`src/handshake_core.zig:99,103-108`,
  `src/certificate_chain.zig:89-96`): the schemes that signed the certificates,
  which is what a peer must accept in `signature_algorithms_cert`. The scheme
  the server will sign its CertificateVerify with is `creds.signer.scheme`
  (`src/signature.zig:115-119`). A P-256 leaf issued by an RSA CA has
  `required` naming RSA-PSS and signs with ECDSA. Sizing from `required` would
  read the wrong set.
- `Signer` is `{ scheme, context, sign }`. It has no key size, and nothing in
  `crypto`'s `sign` namespace reports one (`crypto/src/backend.zig:296-330`).
  `PrivateKey.signer()` is the only constructor (`src/signature.zig:478-480`).

So the faithful copy of BoringSSL and wolfSSL is one field on `Signer`, filled
where the key is loaded, mirroring `EVP_PKEY_size` or `wc_RsaEncryptSize`. That
is a `crypto` accessor plus a public struct field, in three repos.

What a scheme table alone would give, and why it is refused:

| scheme | signature length | source |
|---|---|---|
| `ecdsa_secp256r1_sha256` | 72 | DER `ECDSA-Sig-Value` ceiling for a P-256 order; RFC 8446 §4.2.3 binds the scheme to P-256 |
| `ecdsa_secp384r1_sha384` | 104 | same, P-384 |
| `ed25519` | 64 | RFC 8032 §5.1.6 |
| `mldsa44/65/87` | 2,420 / 3,309 / 4,627 | `mldsa.ParameterSet.signatureLen()` |
| `rsa_pss_rsae_sha256/384/512` | the modulus | not a scheme property |

Only RSA is missing, and RSA is the case that produced the 512-byte assumption
this repo deleted in #245. `MAX_ENCODED_CLASSIC_SIG_SZ = 512 /* Supports 4096
bit keys */` (`wolfssl/wolfcrypt/types.h:2801`) is literally where that number
came from. A scheme table would either skip RSA, leaving the largest classical
case at the ML-DSA maximum, or rebuild the ceiling that #245 removed.

## The numbers

Measured on this tree, with `quic`'s `flightLen` temporarily taking a 72-byte
signature for the endpoint's own flight and the peer's flight left at 4,627,
then reverted. The raw flight term moves by `4,627 - 72 = 4,555` bytes.

| figure | today | ECDSA P-256 credential | delta |
|---|---|---|---|
| `flightLen` CertificateVerify + framing | 4,642 | 87 | −4,555 |
| `listenBytes(411)` | 34,312 | 29,752 | −4,560 |
| `connect_bytes` | 31,152 | 31,152 | 0 |
| `allocation_bytes` | 41,680 | 37,128 | −4,552 |
| `@sizeOf(Endpoint(Sizing(.{})))` | 58,384 | 58,384 | 0 |

Two odometer readings matter for the follow-up:

- **A client saves nothing.** Its `out` is `helloLen`, and its `peer_handshake`
  must stay at the maximum because the server's flight can carry ML-DSA
  whatever the client holds (`quic/src/tls.zig:297-312`). All of the saving is
  the server's `out`.
- **A compile-time endpoint saves nothing.** `Storage` holds the flights as
  `[@max(server.out, client.out)]u8` (`quic/src/tls.zig:492-510`), a type-level
  array. A credential is a run-time value, so only the allocator path
  (`listenBytes`, `allocation_bytes`) can follow it.

Also measured: shrinking `quic`'s `out` without shrinking the core's
`flightBufferLen` fails the handshake with `error.NoSpace` out of
`Fixed.start`, because the driver checks the core's demanded bound against the
buffer it was handed. The two cannot move separately, which is what
`quic/src/tls.zig:1512-1534` is there to catch. That guard test passes
`.signer = undefined` and `.required = .empty`, so it must also grow a real
signer before anything reads `creds.signer` in `flightBufferLen`.

## Recommendation

Do not change the formula. Record the finding and take the unblocking change as
its own slice if the 4.5 KB per server endpoint is worth three repos:

1. `crypto`: a `sign` accessor returning the key's signature capacity, the
   `EVP_PKEY_get_size` equivalent. One function per backend.
2. `tls`: `Signer` gains that capacity, filled in `PrivateKey`'s five loaders;
   `flightBufferLen` uses `creds.signer`'s value for the CertificateVerify term
   and leaves the receive side at `max_certificate_verify_signature_len`, with a
   doc comment saying why the two sides differ and citing OpenSSL's
   `CERTIFICATE_VERIFY_MAX_LENGTH` for the receive rule.
3. `quic`: `Flight.lengths` and `listenBytes` take the credential, `peer_handshake`
   stays at the maximum, and the mirror guard keeps its current job.

Until then the doc comment on `max_certificate_verify_signature_len` should say
which side of this line the constant is on: it is the receive-side rule and the
no-allocation fallback, not a guess at RSA.
