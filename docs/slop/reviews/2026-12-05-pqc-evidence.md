# Evidence audit: commit c722a52 (X25519MLKEM768 by default) and issues #245, #246, #247

I couldn't write the report to the configured path because no write tool is available, so the full artifact is below. I changed no repo files. Everything was checked against `HEAD` = c722a52, read with `git show HEAD:` or a `git archive HEAD` copy in `/tmp`, which I deleted afterwards.

**The working tree is dirty and changed while I worked.** Someone has uncommitted edits in progress. They add `group` to the core's client and server `Connected` structs and to `EstablishedSession`, and add `ClientHandshake.negotiatedGroup()`, which is #246 work. More files changed later, including a new untracked `src/test/openssl_replay_gate.zig`. None of this counts as evidence. The verdicts below are about c722a52 only.

**Bottom line:** the default does what the commit says for `x25519_mlkem768` and `secp256r1_mlkem768`, and the new tests are good. Two prose claims are wrong at `HEAD`, though, and one behaviour change has no test guarding it.

## Results of the probes and mutation checks I ran (OpenSSL backend, Debug, `/tmp` copy of HEAD)

| Probe | Result |
|---|---|
| ClientHello length, default vs `.hybrid = .empty` | 1452 vs 230: **grows by 1222 bytes** |
| ServerHello length, hybrid vs classical | 1183 vs 95: **grows by 1088 bytes** |
| `capabilities.recommended_server_groups` on OpenSSL | `{ .x25519_mlkem768, .secp256r1_mlkem768 }`, with **no `secp384r1_mlkem1024`** |
| `server.negotiatedGroup()` right after `acceptClientHello` | `.x25519_mlkem768` |
| `server.negotiatedGroup()` once the handshake is connected | **`null`** |
| Client advertises `x25519_mlkem768` without sending its share, plus an X25519 share | Default server sends a **HelloRetryRequest**. A server with `hybrid_groups = &.{}` completes the handshake over X25519. |
| Native `example-in_memory_handshake` with a print added | Negotiates `.x25519_mlkem768`; ClientHello is 1482 bytes. The example does not assert the group. |
| Mutation: put X25519 back ahead of the hybrid group in `writeSupportedGroups` and `writeKeyShares` | **Full OpenSSL test binary still green: 1102 passed, 0 failed, 9 skipped.** This binary includes the OpenSSL interop tests. |
| Mutation: server default `hybrid_groups = &.{}` | "default policies negotiate X25519MLKEM768 end to end" fails at `handshake_server_scenarios.zig:10091`, the right assertion |
| Mutation: client default `hybrid = .empty` | "start: the default policy sends an X25519MLKEM768 share" fails at `ClientHandshake.zig:281`; the end-to-end test fails at :10091 |

GitHub Actions `ci` run 47343841531 on c722a52 was green, including the `ci`, `check`, `check-backend-boringssl`, and `integrations-ci` jobs. The commit message doesn't cite that run.

## Claim-by-claim verdicts

### 1. PRODUCTION_READINESS.md row "RFC 10024 hybrid groups | Proven, default on"

| Clause | Verdict | What settles it |
|---|---|---|
| `ClientHandshake` shares `x25519_mlkem768` | **Verified**, except on approved-only builds | `capabilities.zig:368-380` (`HybridPolicy.recommended`); `ClientHandshake.zig:341-343` defaults `hybrid` to `.recommended`; test at `ClientHandshake.zig:262-283`, mutation-checked. Approved-only resolves to `.empty` (`capabilities.zig:75-78`, test at :530-534). The row doesn't mention that exception. |
| `ServerConfig` answers every hybrid group the backend implements | **Wrong** on OpenSSL, AWS-LC and BoringSSL | `capabilities.zig:412-421` leaves out `secp384r1_mlkem1024`. Those three backends implement it (`all_groups`, `capabilities.zig:55-62`). Serving it needs a P-384 keypair (`ServerHandshake.zig:590-598`, `handshake_core.zig:2267-2273`). True only on native, which lacks that group (`capabilities.zig:64-72`). |
| An in-memory default-policy handshake reaches application data over the hybrid group | **Verified** on libcrypto backends | Test "default policies negotiate X25519MLKEM768 end to end" (`handshake_server_scenarios.zig:10070-10094`) calls `finishInMemoryHandshake` (:10024-10065), which exchanges ping and pong. `src/test.zig:52` imports it, so it runs on OpenSSL, AWS-LC and BoringSSL. It does **not** run on native, and it is skipped on approved-only. Mutation-checked (table above). |
| Provider-backed ML-KEM on OpenSSL, AWS-LC, BoringSSL | **Verified** (this text predates the commit) | The pinned `baskingspot/crypto` at 47f47b3: `backend_aws_lc.zig:41` uses `EVP_PKEY_KEM`, `backend_boringssl.zig:49` uses `EVP_PKEY_generate_from_alg`, and `backend_openssl.zig` has `kemKeygen`. |
| OpenSSL interop and the upstream tlsfuzzer matrix | **Verified, with a caveat** | The interop tests set the policy explicitly (`interop.zig:916-929`, `:1633-1653`), so no interop test runs the shipped defaults. The client wire bytes match the default's, so the evidence carries over for the client. |
| "A caller that must not serve classical key exchange reads `ServerHandshake.negotiatedGroup()`" | **Overstated (partial)** | At `HEAD`, the core server's `negotiatedGroup` (`handshake_core.zig:2385-2389`) only reads the client-flight and negotiation phases, and `Server.Connected` (:2151-2157) has no group field. The method returns `null` once connected (probe) and during HelloRetryRequest. It is usable only between `acceptClientHello` and `processClientFinished`. `tls-std`'s `Info` (`integrations/tls-std/src/root.zig:291-302`), `tls-nonblocking` and the C ABI don't expose it at all. The only test checks it right after `acceptClientHello` (:10092), which is the window where it works. |

### 2. CHANGELOG.md, Unreleased

- **"`hybrid_groups` defaults to every hybrid group the backend implements"**, plus the Added bullet's "every implemented group on a server": **wrong**, same reason as item 1.
- **"carries a 1216-byte ML-KEM share"**: **imprecise.** 1216 bytes is the whole X25519MLKEM768 share (1184 ML-KEM + 32 X25519). The hello grows by 1222 bytes.
- **"an out buffer sized for a classical first flight fails with `error.BufferTooShort`"**: verified for the client (`client_hello.zig:504`/`:751`). Users of `max_out_len` or `OutBuffer` (= `frame.max_wire_record_len`) are not affected.
- **Missing breaking changes:**
  - **ServerHello buffers:** the ServerHello grows by 1088 bytes when the default server answers a hybrid share. The commit's own test diff had to widen dozens of `[256]u8` server buffers to 2048.
  - **C ABI:** `baskingspot_tls_client_start` now emits a hybrid hello, and the C ABI has no way to turn it off (`capi.zig:188-195`). The capi test buffer went from 1024 to 2048.
  - **HelloRetryRequest:** the default server now sends one to a client that advertises a hybrid group without its share, where it used to complete over the classical share (probe; `handshake_core.zig:2863-2879`).
  - **PSK identity size:** the largest identity that fits a one-record ClientHello shrinks by about 1222 bytes. `tls-nonblocking/src/tests.zig` had to cut its identity from 16000 to 14000 bytes.
- **`tls-std`:** "client and server options follow the same defaults" is accurate. It doesn't tell a `tls-std` user what to change: no buffer change, because the buffers are max-record sized. To stay classical, set `.hybrid = .empty` or `.hybrid_groups = &.{}`. There is also no way to read the negotiated group through `tls-std`.
- **"Hybrid groups lead … a server that breaks ties by client order reaches the post-quantum group first"**: true by construction, but **no test guards it** (the ordering mutation above stays green).

### 3. docs/content/_index.md

| Sentence | Verdict |
|---|---|
| Table row: "X25519MLKEM768 by default on both roles, plus SecP256r1MLKEM768 and SecP384r1MLKEM1024" | **Misleading.** The default server answers SecP256r1MLKEM768 too, while SecP384r1MLKEM1024 is opt-in, needs a P-384 keypair, and isn't on native. The row doesn't mention approved-only. |
| "A client advertises and shares `x25519_mlkem768` without any configuration" | **Verified.** The approved-only exception follows in the same paragraph. |
| "a server answers every hybrid group its backend implements" | **Wrong** (item 1). |
| Approved-only exception: "advertise no hybrid groups and no X25519, so a client sends a P-256 first flight" | **Verified** (`capabilities.zig:75-78`, test at :530-534, and the `check-approved-builds` recipe). |
| "`hybrid = .empty` / `hybrid_groups = &.{}` restrict it to classical" | **Verified** (test "hybrid share follows server policy", :10333-10341). |
| `negotiatedGroup()` is how a server application refuses classical key exchange (:731) | **Overstated** (item 1): `null` after connected; usable only between ServerHello and client Finished. |
| "The defaults are the whole configuration" (example) | **Verified**: `server_config.validate()` passes because the default list needs no P-384 keypair. |

### 4. Commit message

- **"Test gates run: … native Debug/ReleaseSafe": overstated as evidence for this change.** The gates ran and CI is green, but on native they exercise very little of it:
  - The native roots are `src/test_native.zig`, which imports `capabilities.zig` but not `ClientHandshake.zig` or the handshake scenario files, and `src/test_native_core.zig`.
  - `test_native_core` runs only the `CertificateRequest offer`, `ClientHello parse failures` and `signature_algorithms_cert` filters (`src/build/tests.zig:39-42`).
  - The native interop tests are filtered to `Ed25519` (:56), and those tests pin `.hybrid = .empty`.
  - So on native, only the two compile-time policy tests at `capabilities.zig:510-541` run. Neither new handshake test runs.
  - Native default-policy coverage end to end is only `example-in_memory_handshake` and `example-tcp_loopback` in `check-native`. My probe shows they now negotiate X25519MLKEM768, but nothing asserts it.
  - Minor: `check-native` also runs ReleaseFast, which the message leaves out.
- **"grows by 1272 bytes": wrong.** Measured growth is 1222 bytes. The 1272 also appears in the `tls-nonblocking` test comment.
- **"`ServerHandshake.negotiatedGroup()` … so an application can refuse a classical connection": overstated** (item 1).
- **The BoringSSL tie-break rationale has no evidence:** no BoringSSL-server hybrid interop test exists, and the ordering mutation survives.
- **No reproduction or mutation check is recorded.** I ran the mutation checks myself (table above). The commit cites no GitHub issue, and none tracks "post-quantum by default".

### 5. Issues #245 and #246

**#245** (ML-DSA authentication):

- **Scheme IDs `0x0904`/`0x0905`/`0x0906`: verified.** The IANA SignatureScheme registry lists `mldsa44`/`mldsa65`/`mldsa87` (draft-ietf-tls-mldsa-06, OIDs 2.16.840.1.101.3.4.3.17-19).
- **"`SignatureScheme` stops at Ed25519 … has no arms for them": verified** (`signature_scheme.zig:11-22`; the enum is non-exhaustive, so the values parse as unnamed).
- **"`recognized_certificate_signature_schemes` therefore rejects any chain carrying one": imprecise.** That private list (:54-65) only filters which schemes from a peer's `signature_algorithms_cert` are kept (`OfferedCertificateSchemes`). An ML-DSA chain is actually rejected in the X.509 parser: `PubKeyAlgo` has no ML-DSA arm (`certificate_parser.zig:570-575`), and `chain_signature_schemes` is at `capabilities.zig:82-92`.
- **Verified as written:**
  - The in-tree parser (`certificate_parser.zig`).
  - The `supportsCertificateVerifyScheme`/`supportsCertificateSignatureScheme` functions (`capabilities.zig:306`/`314`).
  - "An approved-only build advertises no post-quantum algorithm on either axis" (`capabilities.zig:75-104`).
  - "Provider only, the way ML-KEM-1024 already is (#199)" (`capabilities.zig:64-72`; #199 is closed).
- **Gap 3 leaves out BoringSSL**, a supported backend that has ML-DSA.
- **The advisory exists**, published 2026-12-01 (media.defense.gov). Its real title is "Immediate Actions to Push Toward Post-Quantum"; only the PDF filename says "PQC". "Stopgaps RSA 3072 / P-384" roughly matches its section 3 and appendix.

**#246** (the client can't see the group):

- **Verified at `HEAD`:**
  - `ServerHandshake.negotiatedGroup()` exists (`ServerHandshake.zig:380`).
  - The client has no equivalent.
  - `cipherSuite()` exists (`ClientHandshake.zig:560`).
  - `validateServerHelloOffer` (`handshake_core.zig:763`) checks the group, and `provideServerHelloParsed` (:797-800) keeps only `psk` and `retry_group`.
  - `ServerFlight` (:334-341) and `Connected` (:353-360) exist.
- **Wrong: "both before and after `extractEstablished()`"** for a client. `ClientHandshake` has no `extractEstablished`; only `ServerHandshake.zig:398` does.
- **Wrong: "Resumption reports the group from the resumed ticket's handshake, or null when the resumed session carried no key exchange".** The client only ever offers `psk_dhe_ke` (`handshake_core.zig:1132`, `:1668`). Under RFC 8446 §4.2.9, that runs a fresh (EC)DHE, so the group is the one in *this* ServerHello. The value is never null once connected.
- **Wrong: "matching the server's nullability".** The server's method is itself null after connected at `HEAD` (item 1). Matching it would copy the bug.
- **Uncited:** "the AWS-LC group-list bug".

### 6. Issue #247 (deferred P-384)

All four claims are **verified**:

| Claim | What settles it |
|---|---|
| `KeyPairs` has no deferred P-384 | `handshake_key_pairs.zig:21-25` ("P-384 is never deferred"); `deriveFor`'s `else` arm (:94-97) |
| `validateHybridPolicy` returns `MissingP384KeyPair` | Server: `ServerHandshake.zig:590-598`. Core: `Server.supportHybrid` at `handshake_core.zig:2267-2273`. A separate client function of the same name is at `ClientHandshake.zig:464-468`. |
| `initWithP256P384` is the only constructor that sets `p384` | `init`, `initWithP256`, `initDeferredP256` and `initDeferred` all set `p384 = null` (:35-82); :129-141. Callers can also assign the public field directly (`interop.zig:910`, `:1627`), which is also eager. |
| `KeyPairs.Public` contains only `x25519` and `p256` | :28 |

Also verified: the RFC quotes (RFC 10024 §2 lines 110-112; RFC 8446 lines 7997-7998 and 2765), the issue references (#88, #132, #136 exist and are closed), and the `EC_KEY_check_key` re-multiply (`backend_openssl.zig:291`).

Evidence gap: the cost table comes from an uncommitted prototype. `src/bench/key_exchange.zig` is not in `HEAD`, and there is no capture under `docs/research/perf/`. "Apple M4 Pro" next to "AWS-LC (aarch64 Linux)" doesn't say what the second host was.

## Findings by severity

### Blockers

1. **"Every hybrid group the backend implements" is wrong on OpenSSL, AWS-LC and BoringSSL.**
   - It appears in: `PRODUCTION_READINESS.md:41`, `CHANGELOG.md` (both bullets), `docs/content/_index.md:688`, `ServerHandshake.zig:134-136`, `integrations/tls-std/src/root.zig:547-549`, `integrations/tls-std/README.md:310`.
   - Smallest correction: "X25519MLKEM768 and SecP256r1MLKEM768, which need no extra keypair. SecP384r1MLKEM1024 is opt-in: list it and give `KeyPairs` a P-384 keypair (#247)."
2. **The `negotiatedGroup()` refusal claim is partial at `HEAD`.** The method returns `null` once connected, and `tls-std`, `tls-nonblocking` and the C ABI don't expose it.
   - Option one: land the in-progress fix with a test that asserts the group after connect and after `extractEstablished`, red-checked by mutation.
   - Option two, for now, reword `PRODUCTION_READINESS.md`, `_index.md:731` and the CHANGELOG Added bullet: "valid after `acceptClientHello` returns a ServerHello and before `processClientFinished`; check it before writing the ServerHello". Cite #246.

### Required fixes

3. **CHANGELOG breaking-change bullet:**
   - Size: "the hello grows by 1222 bytes (a 1216-byte X25519MLKEM768 share)".
   - Add the ServerHello's 1088-byte growth.
   - Add that the C ABI client now sends a hybrid hello and has no opt-out.
   - Add the HelloRetryRequest the default server sends when a client advertises a hybrid group without its share.
   - Add the smaller PSK identity limit.
   - Tell `tls-std` users that no buffer change is needed, how to opt out, and that `tls-std` can't report the group.
4. **The ordering change has no test.** Add one that asserts the hybrid group comes first in both `supported_groups` and `key_share` for a hybrid hello, and record the mutation check. Leave the BoringSSL-specific rationale out of status prose until BoringSSL-server interop shows it.
5. **`docs/slop/EVIDENCE.md` has no entry for c722a52.** It should record CI run 47343841531, the mutation results above, and the native note: only the compile-time policy tests run natively, and the examples show the hybrid group end to end without asserting it.
6. **PRODUCTION_READINESS row:** add the approved-only exception and the open gaps: #246 (client can't see the group; server null after connect) and #247 (SecP384r1MLKEM1024 isn't in the default). "Proven, default on" is defensible for the two default groups once the prose is fixed.
7. **#246 body:**
   - Replace "after `extractEstablished()`" with "after the client reaches connected".
   - Resumption: "reports the group from the resumed handshake's own ServerHello; never null once connected, since the client only offers `psk_dhe_ke`".
   - Drop "matching the server's nullability".
   - Widen the scope to the server: `null` after connected, and the group missing after `extractEstablished`. Extend #246 rather than opening a new issue.
   - Cite or drop "the AWS-LC group-list bug".
8. **`_index.md` table row:** say the default server answers both P-256-free... more precisely, that the default server answers X25519MLKEM768 and SecP256r1MLKEM768, that SecP384r1MLKEM1024 is opt-in and not on native, and that approved-only builds are classical.

### Optional cleanup

9. Fix the `integrations/tls-nonblocking/src/tests.zig` comment: the key_share is 1220 bytes and the hello grows by 1222, not 1272.
10. `capabilities.zig:369-370`: "the group every deployed stack offers first (RFC 10024 §2)" goes further than the RFC, which says "widely deployed … often … the most practical choice".
11. The `secp256r1_mlkem768` fallback in `HybridPolicy.recommended` can never be reached: every profile that has it also has `x25519_mlkem768`.
12. #245: fix the description of what `recognized_certificate_signature_schemes` does, add BoringSSL, cite draft-ietf-tls-mldsa-06 and the RFC 9881 OIDs, and use the advisory's exact title.
13. #247: name the server function (`ServerHandshake.zig:590`), mention that callers can assign the `p384` field directly, point out that the shipped default leaves SecP384r1MLKEM1024 out for exactly this reason, and commit the benchmark and capture before anyone relies on the numbers.
14. Nothing on GitHub tracks the default change itself.

## Closure recommendation

- **c722a52 status:** keep "Proven, default on", but the docs need the corrections above (blockers 1 and 2, required fixes 3, 5, 6 and 8) before the prose matches the code.
- **#245:** keep open. No implementation exists, and the issue body needs small corrections.
- **#246:** keep open and widen the scope to the server-side `null` after connect and after extraction. The uncommitted working-tree code isn't evidence until it's committed with a mutation-checked test.
- **#247:** keep open. The body is accurate apart from the nuances above.