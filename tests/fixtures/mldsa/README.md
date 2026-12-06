# ML-DSA chain fixtures

OpenSSL 3.6.5, generated 2026-12-06. Three certificates plus the ECDSA leaf
scalar, embedded as base64 sections in `../fixtures.txtar`.

```sh
openssl genpkey -algorithm ML-DSA-65 -provparam ml-dsa.output_formats=seed-only -out root65.key
openssl req -x509 -new -key root65.key -config root.cnf -days 3650 -out root65.pem
openssl genpkey -algorithm ML-DSA-87 -provparam ml-dsa.output_formats=seed-only -out root87.key
openssl req -x509 -new -key root87.key -config root.cnf -days 3650 -out root87.pem
openssl ecparam -name prime256v1 -genkey -noout -out leaf_ec.key
openssl req -new -key leaf_ec.key -subj "/CN=localhost/O=baskingspot" -out leaf_ec.csr
openssl x509 -req -in leaf_ec.csr -CA root65.pem -CAkey root65.key -days 3650 \
    -extfile leaf-ext.cnf -out leaf_ec.pem
openssl genpkey -algorithm ML-DSA-65 -provparam ml-dsa.output_formats=seed-only -out leaf_mldsa.key
openssl req -new -key leaf_mldsa.key -subj "/CN=localhost/O=baskingspot" -out leaf_mldsa.csr
openssl x509 -req -in leaf_mldsa.csr -CA root65.pem -CAkey root65.key -days 3650 \
    -extfile leaf-ext.cnf -out leaf_mldsa.pem
```

`root.cnf` sets `basicConstraints=critical,CA:TRUE` and
`keyUsage=critical,keyCertSign,cRLSign`, with `CN=ML-DSA Test Root, O=baskingspot`
for both roots. `leaf-ext.cnf` sets `CA:FALSE`,
`keyUsage=critical,digitalSignature`, `extendedKeyUsage=serverAuth`, and
`subjectAltName=DNS:localhost`.

The 65 root and both leaves are valid 2026-12-06 through 2036-12-03. Tests
evaluate at 1_800_000_000 (2027-01-15).

The ECDSA leaf scalar (section `mldsa65_leaf_ec_scalar`) is the raw 32-byte
P-256 private key:

```sh
openssl ec -in leaf_ec.key -noout -text
```

The DER is embedded with base64 sections because `just lint-fixtures` rejects
tracked binary files.

## Signing fixtures (2026-12-06)

- `mldsa65_leaf_key_pem`: the seed-only PKCS#8 private key for
  `mldsa65_leaf_mldsa_der`, generated with
  `-provparam ml-dsa.output_formats=seed-only`. Test key only.
- `mldsa65_client_der`: a self-signed ML-DSA-65 client certificate using the
  same key, `CN=ml-dsa client`, `keyUsage=critical,digitalSignature`,
  `extendedKeyUsage=clientAuth`.
- `mldsa65_cv_transcript_hash`: SHA-256 of
  `baskingspot/tls ML-DSA CertificateVerify fixture`.
- `mldsa65_cv_sig`: `openssl pkeyutl -sign -rawin` over the 64-space server
  context, the `TLS 1.3, server CertificateVerify` label, and that hash, with
  the key above. Used by the `verifyCertificateVerify` unit test.
