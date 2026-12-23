# P-521/SHA-512 chain fixture

Small P-521 certificate chain for tls unit tests:

```text
root CA -> intermediate CA -> leaf p521.test
```

The leaf has SAN `DNS:p521.test`. Every link is signed with
ecdsa-with-SHA512. The leaf private key is the existing `ec_p521_key_pem`
fixture in `fixtures.txtar`.

Regenerate with OpenSSL:

```sh
openssl ecparam -name secp521r1 -genkey -noout -out root.key
openssl req -x509 -new -key root.key -sha512 -days 3650 \
  -subj '/CN=tls p521 test root' -out root.crt \
  -addext 'basicConstraints=critical,CA:TRUE,pathlen:1' \
  -addext 'keyUsage=critical,keyCertSign,cRLSign' \
  -addext 'subjectKeyIdentifier=hash'

openssl ecparam -name secp521r1 -genkey -noout -out intermediate.key
openssl req -new -key intermediate.key \
  -subj '/CN=tls p521 test intermediate' -out intermediate.csr
cat > intermediate.ext <<'EOF'
basicConstraints=critical,CA:TRUE,pathlen:0
keyUsage=critical,keyCertSign,cRLSign
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid,issuer
EOF
openssl x509 -req -in intermediate.csr -CA root.crt -CAkey root.key \
  -CAcreateserial -out intermediate.crt -days 2000 -sha512 \
  -extfile intermediate.ext

# leaf.key is the key in the ec_p521_key_pem section of fixtures.txtar
openssl req -new -key leaf.key -subj '/CN=p521.test' -out leaf.csr
cat > leaf.ext <<'EOF'
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature
extendedKeyUsage=serverAuth
subjectAltName=DNS:p521.test
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid,issuer
EOF
openssl x509 -req -in leaf.csr -CA intermediate.crt -CAkey intermediate.key \
  -CAcreateserial -out leaf.crt -days 1000 -sha512 -extfile leaf.ext

openssl x509 -in root.crt -outform DER -out root.der
openssl x509 -in intermediate.crt -outform DER -out intermediate.der
openssl x509 -in leaf.crt -outform DER -out leaf.der
openssl verify -CAfile root.crt -untrusted intermediate.crt leaf.crt
```

Private keys and CSRs are intentionally not committed; the tests only need
the certificates and the leaf key already present as `ec_p521_key_pem`.
