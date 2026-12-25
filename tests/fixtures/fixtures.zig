//! Single entry point for all test fixtures.
//!
//! Consumed as a build module (`@import("fixtures")`) by the test module,
//! examples, and conformance harnesses.
//!
//! Binary fixture data (DER certificates, scalars, signatures) lives in
//! `fixtures.txtar` as base64 sections and decodes at comptime. PEM key files
//! that need to be on disk at runtime (for openssl s_server,
//! addCertsFromFilePath) stay as loose files under `tests/fixtures/`. The
//! rfc8448 and openssl_replay archives decode at comptime too.

const testingx = @import("testingx");

const fx = testingx.fixtures(@embedFile("fixtures.txtar"));

/// RFC 8448 §3 archives. The values resolve at comptime; `find` reads a
/// section by a name that is only known at runtime.
pub const rfc8448 = testingx.fixtures(@embedFile("rfc8448.txtar"));
pub const openssl_replay = testingx.fixtures(@embedFile("openssl_replay.txtar"));

/// Base64-decode a section at comptime into a fixed-size byte array. A name
/// that is not in the archive is a compile error that lists the known names.
fn decodeSection(comptime name: []const u8) [fx.b64(name).len]u8 {
    const bytes = fx.b64(name);
    var decoded: [bytes.len]u8 = undefined;
    @memcpy(&decoded, bytes);
    return decoded;
}

/// Return a raw section as bytes (no base64 decode) — for PEM sections.
fn rawSection(comptime name: []const u8) []const u8 {
    return fx.get(name);
}

// --- DER fixtures (base64-decoded at comptime) ------------------------------

pub const server_cert_der = decodeSection("server_cert_der");
pub const server_ecdsa_cert_der = decodeSection("server_ecdsa_cert_der");
pub const server_ecdsa_ip_cert_der = decodeSection("server_ecdsa_ip_cert_der");
pub const server_ecdsa_scalar = decodeSection("server_ecdsa_scalar");
pub const client_ecdsa_cert_der = decodeSection("client_ecdsa_cert_der");
pub const client_ecdsa_scalar = decodeSection("client_ecdsa_scalar");
pub const rsa_pss_cert_der = decodeSection("rsa_pss_cert_der");
// ML-DSA chain fixtures (#245). The 65 root is self-signed and issues both an
// ECDSA P-256 leaf and an ML-DSA-65 leaf; the 87 root carries the same subject
// name so a parameter-set mismatch can be tested. Provenance:
// tests/fixtures/mldsa/README.md.
pub const mldsa65_root_der = decodeSection("mldsa65_root_der");
pub const mldsa65_leaf_ec_der = decodeSection("mldsa65_leaf_ec_der");
pub const mldsa65_leaf_mldsa_der = decodeSection("mldsa65_leaf_mldsa_der");
pub const mldsa87_root_der = decodeSection("mldsa87_root_der");
pub const mldsa65_leaf_ec_scalar = decodeSection("mldsa65_leaf_ec_scalar");
/// CertificateVerify fixture (#245): SHA-256 of
/// "baskingspot/tls ML-DSA CertificateVerify fixture", and the ML-DSA-65
/// signature over the 64-space server context, its 33-byte label, and that
/// hash, produced by `openssl pkeyutl -sign -rawin` with the key inside
/// `mldsa65_leaf_mldsa_der`.
pub const mldsa65_cv_transcript_hash = decodeSection("mldsa65_cv_transcript_hash");
pub const mldsa65_cv_sig = decodeSection("mldsa65_cv_sig");
/// Test-only PEM private key for `mldsa65_leaf_mldsa_der`. The key protects
/// nothing; it exists so the OpenSSL interop test can run an ML-DSA server.
pub const mldsa65_leaf_key_pem: []const u8 = rawSection("mldsa65_leaf_key_pem");
/// Self-signed ML-DSA-65 client certificate (EKU clientAuth) using the same
/// test key, for the required-client-auth path (#245).
pub const mldsa65_client_der = decodeSection("mldsa65_client_der");
/// RSA-2048 certificate signed with RSASSA-PSS (SHA-256, MGF1-SHA-256, salt 32)
/// paired with `rsa_pss_key_pem` (#209).
pub const rsa_pss_signed_cert_der = decodeSection("rsa_pss_signed_cert_der");
/// RSASSA-PSS SubjectPublicKeyInfo with SHA-256/MGF1-SHA-256/salt 32.
pub const rsa_pss_spki_cert_der = decodeSection("rsa_pss_spki_cert_der");
/// PSS signature salt 32 over an SPKI key constrained to the default salt 20.
pub const rsa_pss_spki_salt20_cert_der = decodeSection("rsa_pss_spki_salt20_cert_der");
/// RSASSA-PSS SubjectPublicKeyInfo with absent parameters (unrestricted).
pub const rsa_pss_unrestricted_cert_der = decodeSection("rsa_pss_unrestricted_cert_der");
// RSA-8192 retention-capacity fixtures (#124).
pub const key_capacity_root_der = decodeSection("key_capacity_root_der");
pub const key_capacity_leaf_der = decodeSection("key_capacity_leaf_der");
pub const key_capacity_time: i64 = 1790000000;
pub const ed25519_cert_der = decodeSection("ed25519_cert_der");
pub const chain_leaf_der = decodeSection("chain_leaf_der");
// Self-issued-but-not-self-signed SHA-1 intermediate fixture (audit M4):
// root and intermediate share CN=self-issued.test with different RSA keys; the
// intermediate is signed by the root with sha1WithRSAEncryption, the leaf by
// the intermediate with SHA-256. Provenance: generated with OpenSSL 3.5.9,
// valid 2026-2036; test time 1_800_000_000.
pub const self_issued_sha1_root_der = decodeSection("self_issued_sha1_root_der");
pub const self_issued_sha1_inter_der = decodeSection("self_issued_sha1_inter_der");
pub const self_issued_sha1_leaf_der = decodeSection("self_issued_sha1_leaf_der");
// RSASSA-PSS-signed CA root (rsaEncryption SPKI, PSS-SHA256 signature) and
// an ECDSA leaf it signed with RSA-PSS (audit M6). Generated with OpenSSL
// 3.5.9; valid 2026-2036, test time 1_800_000_000.
pub const pss_ca_root_der = decodeSection("pss_ca_root_der");
pub const pss_ca_leaf_der = decodeSection("pss_ca_leaf_der");
pub const chain_intermediate_der = decodeSection("chain_intermediate_der");
pub const chain_root_der = decodeSection("chain_root_der");
/// P-384/SHA-384 chain: root CA, intermediate CA, and leaf p384.test.
/// Provenance: tests/fixtures/p384-chain/README.md.
pub const p384_chain_leaf_der = decodeSection("p384_chain_leaf_der");
pub const p384_chain_intermediate_der = decodeSection("p384_chain_intermediate_der");
pub const p384_chain_root_der = decodeSection("p384_chain_root_der");
/// P-521/SHA-512 chain: root CA, intermediate CA, and leaf p521.test. The
/// leaf key is `ec_p521_key_pem`. Provenance: tests/fixtures/p521-chain/README.md.
pub const p521_chain_leaf_der = decodeSection("p521_chain_leaf_der");
pub const p521_chain_intermediate_der = decodeSection("p521_chain_intermediate_der");
pub const p521_chain_root_der = decodeSection("p521_chain_root_der");
pub const crosssigned_root_der = decodeSection("crosssigned_root_der");
pub const nc_root_der = decodeSection("nc_root_der");
pub const eku_root_der = decodeSection("eku_root_der");
pub const eku_root_email_only_der = decodeSection("eku_root_email_only_der");
pub const audit_s5_root_der = decodeSection("audit_s5_root_der");
pub const critical_root_der = decodeSection("critical_root_der");
pub const pathlen_root_der = decodeSection("pathlen_root_der");
pub const pathlen_root_plc1_der = decodeSection("pathlen_root_plc1_der");
pub const pathlen_crosssign_root_der = decodeSection("pathlen_crosssign_root_der");
pub const pathlen_crosssign_untrusted_der = decodeSection("pathlen_crosssign_untrusted_der");
pub const audit_s5_leaf_der = decodeSection("audit_s5_leaf_der");
pub const audit_s5_issuer_der = decodeSection("audit_s5_issuer_der");
pub const name_constraints_der = decodeSection("name_constraints_der");
pub const name_constraints_noncritical_der = decodeSection("name_constraints_noncritical_der");
pub const nc_intermediate_der = decodeSection("nc_intermediate_der");
pub const nc_leaf_allowed_der = decodeSection("nc_leaf_allowed_der");
pub const nc_leaf_excluded_der = decodeSection("nc_leaf_excluded_der");
pub const nc_leaf_outside_der = decodeSection("nc_leaf_outside_der");
pub const nc_empty_excluded_intermediate_der = decodeSection("nc_empty_excluded_intermediate_der");
pub const nc_empty_excluded_leaf_der = decodeSection("nc_empty_excluded_leaf_der");
pub const nc_empty_permitted_intermediate_der = decodeSection("nc_empty_permitted_intermediate_der");
pub const nc_empty_permitted_leaf_der = decodeSection("nc_empty_permitted_leaf_der");
// --- issuer ExtendedKeyUsage family (#155) ----------------------------------
// Chain shape and per-case OpenSSL 3.6.5 ground truth are documented in
// tests/fixtures/eku/README.md. The anchor lives there as a loose PEM; every
// presented-chain certificate is a DER section here.

/// CA, EKU=emailProtection only, issued by tests/fixtures/eku/root.crt.
pub const eku_inter_email_der = decodeSection("eku_inter_email_der");
/// serverAuth leaf for victim.test, issued by eku_inter_email_der.
pub const eku_leaf_server_der = decodeSection("eku_leaf_server_der");
/// CA, EKU=anyExtendedKeyUsage, issued by tests/fixtures/eku/root.crt.
pub const eku_inter_any_der = decodeSection("eku_inter_any_der");
/// serverAuth leaf for victim.test, issued by eku_inter_any_der.
pub const eku_leaf_any_der = decodeSection("eku_leaf_any_der");
/// CA, EKU=serverAuth only, issued by tests/fixtures/eku/root.crt.
pub const eku_inter_serverauth_der = decodeSection("eku_inter_serverauth_der");
/// clientAuth leaf, issued by eku_inter_serverauth_der.
pub const eku_leaf_client_der = decodeSection("eku_leaf_client_der");
/// CA, no EKU, issued by tests/fixtures/eku/root.crt.
pub const eku_inter_plain_der = decodeSection("eku_inter_plain_der");
/// serverAuth leaf for victim.test, issued by eku_inter_plain_der.
pub const eku_leaf_plain_der = decodeSection("eku_leaf_plain_der");
/// clientAuth leaf, issued by eku_inter_plain_der (client-chain control).
pub const eku_leaf_client_plain_der = decodeSection("eku_leaf_client_plain_der");
/// CA, no EKU, issued by tests/fixtures/eku/root_email_only.crt.
pub const eku_anchor_email_inter_der = decodeSection("eku_anchor_email_inter_der");
/// serverAuth leaf for victim.test, issued by eku_anchor_email_inter_der.
pub const eku_anchor_email_leaf_der = decodeSection("eku_anchor_email_leaf_der");

pub const crosssigned_leaf_der = decodeSection("crosssigned_leaf_der");
pub const crosssigned_intermediate_der = decodeSection("crosssigned_intermediate_der");
pub const crosssigned_root_cross_der = decodeSection("crosssigned_root_cross_der");

// RFC 5280 extension-policy fixtures (#122).
pub const extension_valid_der = decodeSection("extension_valid_der");
pub const extension_ignored_der = decodeSection("extension_ignored_der");
pub const extension_critical_der = decodeSection("extension_critical_der");
pub const extension_san_application_der = decodeSection("extension_san_application_der");
pub const extension_san_context_der = decodeSection("extension_san_context_der");
pub const extension_san_private_der = decodeSection("extension_san_private_der");
pub const extension_san_set_der = decodeSection("extension_san_set_der");
pub const extension_san_primitive_der = decodeSection("extension_san_primitive_der");

// --- pathLenConstraint family (#118) -----------------------------------------
// Chain shape and per-case OpenSSL ground truth are documented in
// tests/fixtures/pathlen/README.md. Roots live there as loose PEM; every
// presented-chain certificate (intermediates, leaves, cross-signed root)
// is a DER section here.

/// CA, pathlen:0, issued by tests/fixtures/pathlen/root.crt.
pub const pathlen_zero_inter_der = decodeSection("pathlen_zero_inter_der");
/// CA, no constraint, issued by pathlen_zero_inter_der.
pub const pathlen_below_zero_inter_der = decodeSection("pathlen_below_zero_inter_der");
/// CA, no constraint, self-issued (subject DN equals its issuer's, the
/// pathlen:0 CA's DN — RFC 5280 §6.1 self-issued certificate).
pub const pathlen_self_issued_inter_der = decodeSection("pathlen_self_issued_inter_der");
/// CA, no constraint, issued by pathlen_self_issued_inter_der.
pub const pathlen_below_si_inter_der = decodeSection("pathlen_below_si_inter_der");
pub const pathlen_below_zero_leaf_der = decodeSection("pathlen_below_zero_leaf_der");
pub const pathlen_self_issued_leaf_der = decodeSection("pathlen_self_issued_leaf_der");
pub const pathlen_below_si_leaf_der = decodeSection("pathlen_below_si_leaf_der");
/// CA:TRUE pathlen:0 target certificate (RFC 5280 §4.2.1.9: the final
/// certificate may itself be a CA) with serverAuth EKU and digitalSignature
/// KeyUsage, issued by pathlen_zero_inter_der.
pub const pathlen_ca_target_der = decodeSection("pathlen_ca_target_der");
/// Client-auth leaf (no EKU) issued by pathlen_below_zero_inter_der.
pub const pathlen_client_below_zero_leaf_der = decodeSection("pathlen_client_below_zero_leaf_der");
/// Client-auth leaf (no EKU) issued by pathlen_zero_inter_der.
pub const pathlen_client_zero_leaf_der = decodeSection("pathlen_client_zero_leaf_der");
/// CA, pathlen:1, issued by tests/fixtures/pathlen/root.crt.
pub const pathlen_one_inter_der = decodeSection("pathlen_one_inter_der");
/// CA, no constraint, issued by pathlen_one_inter_der.
pub const pathlen_one_mid_inter_der = decodeSection("pathlen_one_mid_inter_der");
/// CA, no constraint, issued by pathlen_one_mid_inter_der.
pub const pathlen_one_deep_inter_der = decodeSection("pathlen_one_deep_inter_der");
pub const pathlen_one_leaf_der = decodeSection("pathlen_one_leaf_der");
pub const pathlen_one_deep_leaf_der = decodeSection("pathlen_one_deep_leaf_der");
/// CA, pathlen:2, issued by tests/fixtures/pathlen/root.crt.
pub const pathlen_multi_outer_inter_der = decodeSection("pathlen_multi_outer_inter_der");
/// CA, pathlen:0, issued by pathlen_multi_outer_inter_der.
pub const pathlen_multi_inner_inter_der = decodeSection("pathlen_multi_inner_inter_der");
/// CA, no constraint, issued by pathlen_multi_inner_inter_der.
pub const pathlen_multi_deep_inter_der = decodeSection("pathlen_multi_deep_inter_der");
pub const pathlen_multi_leaf_der = decodeSection("pathlen_multi_leaf_der");
pub const pathlen_multi_deep_leaf_der = decodeSection("pathlen_multi_deep_leaf_der");
/// CA, no constraint, issued by tests/fixtures/pathlen/root.crt.
pub const pathlen_absent_a_inter_der = decodeSection("pathlen_absent_a_inter_der");
/// CA, no constraint, issued by pathlen_absent_a_inter_der.
pub const pathlen_absent_b_inter_der = decodeSection("pathlen_absent_b_inter_der");
pub const pathlen_absent_leaf_der = decodeSection("pathlen_absent_leaf_der");
/// CA, no constraint, issued by tests/fixtures/pathlen/root_plc1.crt.
pub const pathlen_anchor_mid_inter_der = decodeSection("pathlen_anchor_mid_inter_der");
/// CA, no constraint, issued by pathlen_anchor_mid_inter_der.
pub const pathlen_anchor_deep_inter_der = decodeSection("pathlen_anchor_deep_inter_der");
pub const pathlen_anchor_leaf_der = decodeSection("pathlen_anchor_leaf_der");
pub const pathlen_anchor_deep_leaf_der = decodeSection("pathlen_anchor_deep_leaf_der");
/// Cross-signing of tests/fixtures/pathlen/crosssign_root.crt's subject and
/// key by the untrusted tests/fixtures/pathlen/crosssign_untrusted.crt, with
/// pathlen:0 — RFC 5280 §6.1 trusted-first path building excludes it when the
/// bundle anchors a lower certificate.
pub const pathlen_cross_root_cross_der = decodeSection("pathlen_cross_root_cross_der");
/// CA, no constraint, issued by tests/fixtures/pathlen/crosssign_root.crt.
pub const pathlen_cross_mid_inter_der = decodeSection("pathlen_cross_mid_inter_der");
/// CA, no constraint, issued by pathlen_cross_mid_inter_der.
pub const pathlen_cross_deep_inter_der = decodeSection("pathlen_cross_deep_inter_der");
pub const pathlen_cross_leaf_der = decodeSection("pathlen_cross_leaf_der");

// --- Signature fixtures (base64-decoded at comptime) ------------------------

pub const cv_sig = decodeSection("cv_sig");
pub const rsa_pss_cv_sig = decodeSection("rsa_pss_cv_sig");
pub const rsa_pss_cv_salt20_sig = decodeSection("rsa_pss_cv_salt20_sig");

// --- Captured public RSA chains (#215) ---------------------------------------
// Capture commands, issuer-root provenance, and fingerprints are documented in
// public_chains/README.md. Every presented certificate and both RSA issuer
// roots are DER sections; tests never fetch a chain at run time.
pub const public_google_leaf_der = decodeSection("public_google_leaf_der");
pub const public_google_intermediate_der = decodeSection("public_google_intermediate_der");
pub const public_gts_cross_root_der = decodeSection("public_gts_cross_root_der");
pub const public_cloudflare_leaf_der = decodeSection("public_cloudflare_leaf_der");
pub const public_cloudflare_intermediate_der = decodeSection("public_cloudflare_intermediate_der");
pub const public_example_leaf_der = decodeSection("public_example_leaf_der");
pub const public_example_intermediate_der = decodeSection("public_example_intermediate_der");
pub const public_example_transit_der = decodeSection("public_example_transit_der");
pub const public_example_cross_root_der = decodeSection("public_example_cross_root_der");
pub const public_globalsign_root_der = decodeSection("public_globalsign_root_der");
pub const public_aaa_root_der = decodeSection("public_aaa_root_der");
pub const public_chain_now_sec: i64 = 1_795_339_383;

// Unmodified Wycheproof v1 JSON, pinned in wycheproof/README.md.
pub const wycheproof_rsa_pkcs1_2048_sha256: []const u8 =
    @embedFile("wycheproof/rsa_signature_2048_sha256_test.json");
pub const wycheproof_rsa_pkcs1_3072_sha384: []const u8 =
    @embedFile("wycheproof/rsa_signature_3072_sha384_test.json");
pub const wycheproof_rsa_pkcs1_4096_sha512: []const u8 =
    @embedFile("wycheproof/rsa_signature_4096_sha512_test.json");
pub const wycheproof_rsa_pss_2048_sha256: []const u8 =
    @embedFile("wycheproof/rsa_pss_2048_sha256_mgf1_32_test.json");
pub const wycheproof_rsa_pss_2048_sha384: []const u8 =
    @embedFile("wycheproof/rsa_pss_2048_sha384_mgf1_48_test.json");
pub const wycheproof_rsa_pss_4096_sha512: []const u8 =
    @embedFile("wycheproof/rsa_pss_4096_sha512_mgf1_64_test.json");
pub const wycheproof_mldsa44_verify: []const u8 =
    @embedFile("wycheproof/mldsa_44_verify_test.json");
pub const wycheproof_mldsa65_verify: []const u8 =
    @embedFile("wycheproof/mldsa_65_verify_test.json");
pub const wycheproof_mldsa87_verify: []const u8 =
    @embedFile("wycheproof/mldsa_87_verify_test.json");

// --- PEM key fixtures (raw, not base64-decoded) ------------------------------

/// RSA-2048 PKCS#8 key — the same key material as `rsa_pss_key_pem` and the
/// `rsa_pss/server.crt` certificate. Scheme-inference and pairing fixtures
/// (#112/#113).
pub const rsa_pss_key_pem: []const u8 = rawSection("rsa_pss_key_pem");

/// RSA-2048 PKCS#1 (traditional) container of the same RSA key: the PEM
/// container is parsed by libcrypto, both forms load the same EVP_PKEY (#112).
pub const rsa_pkcs1_key_pem: []const u8 = rawSection("rsa_pkcs1_key_pem");

/// PKCS#8 PBES2/AES-256-CBC encryption of `rsa_pss_key_pem` (passphrase
/// `ztls-fixture-passphrase`). Encrypted keys are not part of the loader
/// contract (#114): this must fail at load without prompting or reading
/// stdin, so it never yields a key.
pub const rsa_pss_key_encrypted_pkcs8_pem: []const u8 =
    rawSection("rsa_pss_key_encrypted_pkcs8_pem");

/// Legacy `Proc-Type: 4,ENCRYPTED` / `DEK-Info` encryption of
/// `rsa_pss_key_pem`, same passphrase as the PKCS#8 form. A distinct
/// container and decrypt path, with the same #114 contract.
pub const rsa_pss_key_encrypted_legacy_pem: []const u8 =
    rawSection("rsa_pss_key_encrypted_legacy_pem");

/// P-256 PKCS#8 key — pairs with `server_cert_der` (CN=test.local) (#112/#113).
pub const ec_p256_key_pem: []const u8 = rawSection("ec_p256_key_pem");
/// P-384 PKCS#8 key — infers ecdsa_secp384r1_sha384 (#112).
pub const ec_p384_key_pem: []const u8 = rawSection("ec_p384_key_pem");
/// P-521 PKCS#8 key — pairs with `p521_chain_leaf_der`; loads and signs where
/// the compiled fastp engine backs P-521 (#237).
pub const ec_p521_key_pem: []const u8 = rawSection("ec_p521_key_pem");
/// Ed25519 PKCS#8 key and its RFC 8410 seed — pairs with `ed25519_cert_der`.
/// OpenSSL 3.6.5 generated the self-signed serverAuth credential on 2026-12-02;
/// its SHA-256 certificate fingerprint starts 9D:2A:E3:44:9E:37:0D:9A.
pub const ed25519_key_pem: []const u8 = rawSection("ed25519_key_pem");
pub const ed25519_seed = decodeSection("ed25519_seed");
/// secp224r1 PKCS#8 key — loads everywhere but has no TLS 1.3 ECDSA scheme
/// (RFC 8446 §4.2.3): the deterministic loads-then-rejects inference vector.
pub const ec_secp224r1_key_pem: []const u8 = rawSection("ec_secp224r1_key_pem");

// --- OpenSSL-generated private-key containers (#216) ------------------------
// DER stays base64-encoded in the txtar archive. SEC1 PEM stays raw. All keys
// derive from the existing public fixtures; no tracked binary files are added.
pub const native_p256_pkcs8_der = decodeSection("native_p256_pkcs8_der");
pub const native_p256_sec1_der = decodeSection("native_p256_sec1_der");
pub const native_p256_sec1_pem: []const u8 = rawSection("native_p256_sec1_pem");
pub const native_p384_pkcs8_der = decodeSection("native_p384_pkcs8_der");
pub const native_ed25519_pkcs8_der = decodeSection("native_ed25519_pkcs8_der");
pub const native_rsa_pkcs1_der = decodeSection("native_rsa_pkcs1_der");
pub const native_ec_parameters_pem: []const u8 = rawSection("native_ec_parameters_pem");
pub const native_server_cert_pem: []const u8 = rawSection("native_server_cert_pem");
pub const native_p256_sec1_compressed_der =
    decodeSection("native_p256_sec1_compressed_der");
pub const native_p384_sec1_der = decodeSection("native_p384_sec1_der");
