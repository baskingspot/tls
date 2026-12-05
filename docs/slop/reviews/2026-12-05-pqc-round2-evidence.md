# Round-two evidence audit: `c722a52..bd93e63` (7b3d72e, bd93e63)

I couldn't write the report to its output path because no file-write tool is available, so the full artifact is below. I changed no tracked files. All builds, mutations and probes ran in a throwaway `git worktree` at `/tmp/tls-audit`, which I removed afterwards.

**The main tree moved while I worked.** HEAD is now `6bea765`, committed after `bd93e63`. There are also uncommitted edits in `src/handshake_core.zig`, `handshake_key_pairs.zig`, `hybrid_kex.zig` and `src/test/handshake_core_phases.zig`. None of that is evidence for this delta.

**Bottom line:** the group accessors work and their tests catch a regression. Three claims are false:
- The P-384 deferral test does not assert what 7b3d72e and the #247 comment say it asserts.
- A gate did run the replay before bd93e63 (`check-memory`), so "no gate ever ran it" is wrong.
- `captureMatchesBackend()` does not skip the bench rows. It fails them.

## Mutation and probe results

All on macOS aarch64, Zig 0.17.0, Debug, with the testingx runner.

| # | Change | Result |
|---|---|---|
| M1 | Remove `if (phase == .connected)` from `Server.negotiatedGroup` | **Red**, null unwrap at `handshake_server_scenarios.zig:10099` and `interop.zig:320` |
| M2 | Same change in `Client.negotiatedGroup` | **Red** at `:10098`, `:10135` and `interop.zig:1010` |
| M3 | Delete both RFC 8446 §4.1.4 checks in the core `acceptHelloRetryRequest` (`handshake_core.zig:1201-1204`) | **Full OpenSSL suite green: 1108 passed.** Nothing guarded the check at `bd93e63`. |
| M4 | `deriveFor` calls `deriveP384()` on every call, whatever the group | **Full suite green: 1108 passed** |
| M5 | `initDeferredWithP384` derives P-384 eagerly and marks it derived | **Red**: the HRR matrix fails (`derived.eql(.empty)` after the HRR), as does the unit test "deriveFor secp384r1 matches…" |
| P1 | At `c722a52`, replay the old capture four ways (default config; with `insecure_no_chain_anchor`; with a fixed P-256 key; fixed P-256 plus insecure) | `AuthenticationFailed` for all 3 suites in all 4 variants |
| P2 | At `bd93e63`, replay the new capture with a random P-256 key | `AuthenticationFailed` |
| P2 | Same, with a fixed P-256 key but no `insecure_no_chain_anchor` | `MissingTrustAnchor` |
| P2 | Same, with fixed P-256 and insecure | OK |
| P3 | Fresh `zig build generate-replay-fixtures -Dcrypto=openssl` (OpenSSL 3.6.5) | Same layout and record types. The CertificateVerify record is ±1 byte (aes128 96→97, aes256 96→95), which is ECDSA DER length variation. The fresh capture passes the gate. |
| P4 | Old (`c722a52`) capture placed into `bd93e63` | Gate **red**: "replay fixture aes128.records.b64 failed: AuthenticationFailed" |
| P5 | Approved-only (OpenSSL) suite, `c722a52` vs `bd93e63` | 60/1110 skipped → 69/1117. Five core HRR tests that used to run there now skip (item 1). |

Full suites at `bd93e63`:

| Backend | Passed | Skipped | Total |
|---|---|---|---|
| OpenSSL | 1108 | 9 | 1117 |
| AWS-LC | 1107 | 10 | 1117 |
| BoringSSL | 1102 | 15 | 1117 |
| Native | 334 | 6 | 340 |

## 1. Commit 7b3d72e

**"The server accessor now survives `.connected`": verified.**
- `handshake_core.zig:2412-2417` adds a `.connected` arm that reads `Server.Connected.group`, which is set in `processClientFinished`.
- `ServerHandshake.extractEstablished` passes that group to `EstablishedSession.init`. `EstablishedSession.negotiatedGroup()` returns it.
- The test reads both, `handshake_server_scenarios.zig:10096-10102`, and M1 turns it red.
- "All phases" has two caveats:
  - Both roles return `null` during the retry wait (`wait_client_hello2`). That is consistent with "null before a ServerHello".
  - "After extraction" applies to the server only. `ClientHandshake` has no `extractEstablished` (`ServerHandshake.zig:399` is the only one).
- Untested: `tls-std`'s `ServerEngine.negotiatedGroup()`. The `tls-std` test asserts only the client's `Info.group`.
- Minor: `processClientFinished` does `saved.selected_group orelse return error.UnexpectedMessage` after it has already pushed the queue events and updated the transcript. It can't be reached, because all three ServerHello paths set the group, but it should be `.?`, or come before the mutations.

**"Core HRR tests now retry an advertised-only hybrid group": overstated.**
- **OpenSSL, AWS-LC, BoringSSL:** true. All five tests run and pass.
- **Native:** the tests never run. `src/test_native.zig` imports only primitives, and `test_native_core` is filtered (`src/build/tests.zig:39-42`).
- **Approved-only:** they **skip** (P5). Approved-only now has no core-level HRR coverage at all; the `ClientHandshake` HRR tests already skipped there.
- The commit says "the only legal retry this encoder can produce". That is true of the encoder, but `ClientHandshake` tests get a legal classical retry from a hand-built hello (`encodeClientHelloMissingP256ShareForTest`).
- The new §4.1.4 rejections were unguarded at `bd93e63` (M3). Uncommitted tests in the main tree target them; they don't count until committed with a recorded red run.

**"The hybrid matrix test asserts exactly that": wrong.**
- What the matrix asserts:
  - Only the `secp384r1_mlkem1024` case builds its server from `initDeferredWithP384`.
  - The in-memory matrix asserts `derived == {p384}` once that same group is selected.
  - The HRR matrix asserts `derived == {}` after the HRR and `{p384}` after ClientHello2.
- No case configures a P-384 key and then selects another group. The X25519 and P-256 cases use `deferredTestKeyPairs()`, which has `p384 = null`.
- The claimed property is "no P-384 derivation on connections that select another group". M4 breaks exactly that property and the whole suite stays green.
- The matrix catches only an eager-at-construction regression (M5).

## 2. Commit bd93e63

**"The committed replay capture could not replay on any backend": verified at `c722a52`, but the stated cause is wrong.**
- The capture was recorded 2026-05-31 (`9a645bb`). `aa87254` only renamed the file.
- At that time the generator's hello was X25519-only (`ztls.ClientHandshake.init(client_keypair)`). The client P-256 share arrived on 2026-07-04 (`b6aee2c`, not an ancestor of `9a645bb`).
- So the committed capture was **not** made by a client that drew P-256 from the RNG. The triage's "could never replay" is wrong: it matched its own hello when it was recorded.
- P1 shows that fixing the RNG alone does not revive the old capture. The hello had drifted.
- P2 shows a third fault the message leaves out: the replay set no trust policy, so it fails with `MissingTrustAnchor` once the transcript does match. `bd93e63` fixes all three faults together (fixed P-256, a regenerated capture, `insecure_no_chain_anchor`).
- **"no gate ever ran the replay, so nobody saw it": wrong.**
  - `just ci` runs `check-memory` on Linux (`justfile:23`). That runs `BenchmarkClientHandshakeReplay` in ReleaseFast under Memcheck, and only counts three result lines (`scripts/check-memory.sh:43-63`).
  - So a gate did run the replay. `catch unreachable` plus line counting hid the failure.
  - The same failing path was recorded as replay rows in these captures:
    - `docs/research/perf/20260705-183821-ec2-c7i-large`
    - `docs/research/perf/20260712-102422-ec2-c7i-2xlarge`
    - `docs/research/perf/20260713-003534-macos-m1max`
    - `docs/research/perf/20261202-215006-ec2-c7g-2xlarge`
  - The June 13 capture (`c709742`) probably measured the same failure, but I only read the code: `307ec70` (an ancestor) requires a trust policy, and that replay set none. I didn't build that revision.
  - `docs/slop/EVIDENCE.md:1036`, "all three replay rows" of Memcheck ownership evidence, has the same problem.

**"The capture is regenerated": verified.** P3 shows a fresh capture is structurally identical and replays. P4 shows the gate goes red on the stale capture. "Re-recorded from OpenSSL 3.6.5" matches the devshell's `openssl version`. "1108 passed" is verified.

**"`captureMatchesBackend()` skips … rather than failing": wrong for the bench, and vacuous for the native gate.**
- **OpenSSL:** returns true. The gate passes, and `zig build bench -Dcrypto=openssl -- --filter ClientHandshakeReplay --benchtime=1x` prints three rows and exits 0. The gate also passes on AWS-LC and BoringSSL.
- **Native, bench:** returns `error.SkipZigTest` (`record_protection.zig:94`). testingx's bench runner maps any error other than `BenchmarkSkipped` to failure (`testingx/src/bench.zig:1127-1131`). `zig build bench` on native prints `# FAIL: ClientHandshakeReplay/…` three times and **exits 1**. The fix is `return b.skip();`.
- **Native, gate:** never compiled. `src/test.zig` isn't a native root, so "skips the gate" means nothing there.
- **Approved-only:** the gate skips (P5).
- `src/test/openssl_replay_gate.zig:15-17` says the archive "was recorded against the native backend's ClientHello". **Wrong:** it was recorded on OpenSSL and replays on all three libcrypto backends. Native is the excluded row, because it adds `rsa_pss_rsae_sha512` (`capabilities.zig:125-132`).

## 3. PRODUCTION_READINESS.md:41

| Clause | Verdict |
|---|---|
| `ClientHandshake` shares `x25519_mlkem768` | Verified. The approved-only exception is still not stated (carried over from round 1). |
| `ServerConfig` answers both ML-KEM-768 hybrids | Verified on the libcrypto backends and native (`recommended_server_groups`). Not on approved-only, which the row doesn't say. |
| "(the P-384 hybrid is opt-in because it requires a P-384 keypair)" | Verified: `validate`/`supportHybrid` return `MissingP384KeyPair`. |
| In-memory default-policy handshake reaches application data | Verified on the libcrypto backends. Doesn't run on native. |
| OpenSSL interop | Stronger now: the default policy interoperates in both directions (new `interop.zig` tests pass on OpenSSL, AWS-LC and BoringSSL). |
| "A caller on either role reads `negotiatedGroup()` while connected and after extraction (client, server, and `EstablishedSession`)" | **Overstated.** "While connected" is verified and mutation-checked for both roles (M1, M2). "After extraction" is server-only. It isn't reachable through the C ABI. `tls-nonblocking` has no accessor (only the public `hs`/`engine` fields). The `tls-std` server accessor is untested. |

**Smallest correction:**

> Both roles report `negotiatedGroup()` once connected; the server's group survives `extractEstablished()` as `EstablishedSession.negotiatedGroup()`. The C ABI does not expose it.

Also add the approved-only exception and cite #246 and #247.

## 4. CHANGELOG (7b3d72e)

- **1216, 1222, 1120 and 1088: verified.**
  - 1216 and 1120 come from `kex.zig:88-89` (1184+32 and 1088+32) and `kex.zig:136`.
  - 1222 and 1088 were measured in round 1: a 1452- vs 230-byte ClientHello record, and a 1183- vs 95-byte ServerHello. This delta didn't change the encoder.
  - "1216-byte key_share" should read "key_exchange"; the KeyShareEntry is 1220 bytes.
  - The C header says "1216-byte ML-KEM share". The ML-KEM part is 1184 bytes.
- **`KeyPairs.initDeferredWithP384` entry: right about the code path, overstated as evidence.** `deriveFor` reaches `deriveP384` only for `secp384r1` (`handshake_key_pairs.zig:107-115`). No test guards that (M4), and no measurement is committed.
- **Breaking-change wording: inconsistent.** "it requires a P-384 keypair on every connection" contradicts the Added bullet. The same phrase is in `_index.md` and the `tls-std` README.
  - Suggested wording: "requires a configured P-384 keypair; `initDeferredWithP384` derives it only on connections that select a P-384 group."
- **Stale: wrong.** The `HybridPolicy.recommended` bullet still says "every implemented group on a server". The triage says that was fixed.
- **Missing entries:**
  - The core `Client.acceptHelloRetryRequest` now returns `UnsupportedKeyShareGroup` / `IllegalParameter`.
  - `EstablishedSession.init` takes a `group` argument.
  - `KeyPairs.Public` gains `.p384`, which breaks exhaustive switches.
  - Still missing from round 1: the C ABI's hybrid default and lack of an opt-out (now only in the header), the default server's HRR for an advertised-but-unshared hybrid, and the smaller PSK identity budget.

## 5. Issues

**#246 (open): not closable.**

| Acceptance criterion | Status | Evidence |
|---|---|---|
| Client reports X25519MLKEM768 | Met for a connected client (M2) | Client extraction doesn't exist; the server extraction case is met. The issue body still asks for client extraction. |
| Client that fell back reports X25519 | Met | `handshake_server_scenarios.zig:10135`, red under M2 |
| Resumption reports the group | **Not met**: no test | The issue comment admits it |
| Opt-in strict policy (`requireHybrid`) aborts with a readable alert | **Not implemented** | — |

The issue comment discloses both gaps honestly. The triage's "#246: Implemented" overstates it.

**#247 (open): not closable on the claimed evidence.**

| Proposal item | Status | Evidence |
|---|---|---|
| 1. `p384` in `KeyPairs.Public` | Met | — |
| 2. `initDeferredWithP384`; eager constructors stay `.full` | Met | `.full` includes `.p384` |
| 3. `.secp384r1` arm in `deriveFor`, with the redraw rule | Met | Two unit tests |
| 4. `ClientHandshake` still refuses deferred keypairs | Met by construction | `derived = .empty` ≠ `.full` at `ClientHandshake.zig:426`. The refusal test doesn't list the new constructor. |

- The issue comment says "an X25519MLKEM768 handshake on a P-384-capable server derives no P-384 key … the tests prove the derivation does not happen". That is **false**: M4 survives.
- No benchmark ships. `src/bench/key_exchange.zig` doesn't exist and there's no capture. The comment says this and makes no wall-clock claim, which is correct.

## 6. The triage's "Rejected, with evidence" section

- **tls-nonblocking hybrid knob: verified for `Client` and `Server`, incomplete overall.**
  - `Client.init` takes `config: Handshake.Config` (`Client.zig:103-108`).
  - `Server.Options.handshake: Handshake.ServerConfig = .{}` (`Server.zig:19`).
  - But `SocketClient.init` builds its `Config` internally and exposes no knob (`SocketClient.zig:118-160`). The C ABI also still has no opt-out.
- **Native gate: verified.**
  - The native binary has 340 tests and none from `ClientHandshake`.
  - I added `_ = @import("ClientHandshake.zig")` to `test_native.zig` and reproduced the failure: the `PrivateKey.sign` RSA-PSS tests fail with `error.RsaUnsupported`, plus one `LibcryptoFailed`/`UnsupportedPrimitive` mismatch.
  - The gap is filed as #249 (open), and the fuzz gap as #248 (open). The triage should cite both numbers.

## Findings by severity

### Blockers

1. **#247's closure evidence is false.** Add a test that configures `initDeferredWithP384`, negotiates X25519MLKEM768 and SecP256r1MLKEM768, and asserts `!derived.contains(.p384)`. Record M4 going red. Correct the issue comment.
2. **#246 is not "implemented".**
   - Add a resumption test that pins `negotiatedGroup()`.
   - Either implement `requireHybrid`, or record an explicit decision (Matt's) dropping criterion 4 and edit the acceptance list.
   - Fix the triage row.

### Required fixes

3. `record_protection.zig:94`: replace `error.SkipZigTest` with `return b.skip();`. Today a native bench run exits 1.
4. The replay history.
   - Add a forward pointer in `docs/research/PERFORMANCE.md` §3 saying the `BenchmarkClientHandshakeReplay` rows in the four captures listed under item 2 did not complete a handshake. The June 13 capture likely didn't either.
   - Correct `docs/slop/EVIDENCE.md:1036`.
   - Leave the captures themselves untouched.
5. Add `docs/slop/EVIDENCE.md` entries for `c722a52`, `7b3d72e` and `bd93e63`, with M1–M5, P1–P5 and the suite counts. There are none today.
6. Commit the core §4.1.4 rejection tests (M3), with the red run recorded. They are in progress in the working tree.
7. CHANGELOG: fix the stale Added bullet, the "on every connection" wording, "key_share", and the missing entries in item 4.
8. `PRODUCTION_READINESS.md:41`: apply the correction in item 3.
9. Fix the provenance comment at `openssl_replay_gate.zig:15-17`.
10. Record the approved-only HRR coverage loss (five tests) as residual scope.

### Optional cleanup

11. Make the late `orelse return error.UnexpectedMessage` in `processClientFinished` a `.?`, or move it before the mutations.
12. Rephrase "The server's `Connected` struct no longer duplicates…" in 7b3d72e: the diff doesn't change that struct.
13. Add `initDeferredWithP384` to the test "init refuses deferred X25519 or P-256 keypairs".
14. Add a `tls-std` test for `ServerEngine.negotiatedGroup()`.
15. `6bea765`, after this delta, pins the C header constant to the engine. I haven't audited it.

## Closure recommendation

- **#246:** keep open. Remaining: the resumption test, plus `requireHybrid` or an explicit decision to drop it.
- **#247:** keep open until blocker 1 lands with a recorded mutation check. No performance claim may cite it.
- **7b3d72e and bd93e63:** the code is good. Keep the readiness status as is once required fixes 4, 5, 7 and 8 land. #249 and #248 stay open.