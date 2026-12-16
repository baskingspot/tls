# Server ECDSA fixture

P-256 self-signed server certificate for in-memory tls server handshake tests.
The private scalar is committed because this is a public test fixture, not a
trust anchor or production credential.

Subject/SAN:

```text
CN=ztls.server.test
DNS:ztls.server.test
```

Regenerate:

```sh
openssl ecparam -name prime256v1 -genkey -noout -out server.key
openssl req -x509 -new -key server.key -sha256 -days 3650 \
  -subj '/CN=ztls.server.test' -out server.crt \
  -addext 'basicConstraints=critical,CA:FALSE' \
  -addext 'keyUsage=critical,digitalSignature' \
  -addext 'extendedKeyUsage=serverAuth' \
  -addext 'subjectAltName=DNS:ztls.server.test'
openssl x509 -in server.crt -outform DER -out server.der
openssl ec -in server.key -noout -text > key.txt
uv run --script - <<'PY'
# /// script
# requires-python = ">=3.14"
# dependencies = []
# ///
import re, pathlib
text=pathlib.Path('key.txt').read_text().splitlines()
out=[]; flag=False
for line in text:
    if 'priv:' in line:
        flag=True; continue
    if 'pub:' in line:
        flag=False
    if flag:
        out.append(re.sub(r'[^0-9a-fA-F]', '', line))
pathlib.Path('scalar.bin').write_bytes(bytes.fromhex(''.join(out)))
PY
```

## Address-literal leaf

`server_ecdsa_ip_cert_der` is a second self-signed leaf over the same
`server_ecdsa_scalar` key with an `iPAddress` SAN instead of a DNS name, so an
address-literal client host (`127.0.0.1`) verifies against it (RFC 9525 §6.2.1)
while sending no SNI (RFC 6066 §3). Regenerate it from the key above:

```sh
openssl req -x509 -new -key server.key -sha256 -days 3650 \
  -subj '/CN=ztls.server.test' -out ip.crt \
  -addext 'basicConstraints=critical,CA:FALSE' \
  -addext 'keyUsage=critical,digitalSignature' \
  -addext 'extendedKeyUsage=serverAuth' \
  -addext 'subjectAltName=IP:127.0.0.1'
openssl x509 -in ip.crt -outform DER -out ip.der
```
