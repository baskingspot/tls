# Adversarial security review — c722a52 "kex: default to X25519MLKEM768 on both roles"

Date: 2026-12-05. Reviewer: security-reviewer (read-only pass, no code changes, no PoCs).
Target: `/Users/matt/code/baskingspot/tls` @ `c722a521a4a3d5acf52531913fbaf07893a96f30` (HEAD).

## Working-tree caveat

The checkout is **dirty with uncommitted follow-up work I did not make**. It
started at 9 modified files (+130/-46) and grew to 11 modified + 2 untracked
during this session — a concurrent process is editing the tree (file mtimes
13:50-13:54 fall inside my review window; none of the edits are mine). The
work threads the negotiated group into `EstablishedSession`, adds
`ClientHandshake.negotiatedGroup()` and a `Client.negotiatedGroup()`, and
exposes it through `tls-std`'s `Info` and `ServerEngine`, plus an openssl
replay-gate fixture refresh. This review is of the **commit**; every line
citation below was re-derived from `git show HEAD:<file>` for the dirty
files, so the numbers are HEAD-accurate regardless of the concurrent edits.
Where the uncommitted work already fixes a finding, that is noted in the
finding.

## Method and evidence basis

- Full diff read, plus the surrounding machinery in `handshake_core.zig`,
  `ClientHandshake.zig`, `ServerHandshake.zig`, `client_hello.zig`,
  `server_hello.zig`, `capabilities.zig`, `hybrid_kex.zig`, `mlkem.zig`,
  `kex.zig`, `alert.zig`, and the pinned `baskingspot/crypto` backend
  (`47f47b3`) for the primitive checks.
- Reproduced (test runs): `zig build test -Dcrypto=native` — 332 passed,
  0 failed, 6 skipped; `zig build test -Dcrypto=openssl` — 1102 passed,
  0 failed, 9 skipped. `zig build test` compiles the working tree, so these
  ran at HEAD plus the uncommitted diff present at the time (the
  negotiatedGroup threading, which adds fields without altering the paths
  under review); the openssl run overlapped the concurrent edits and still
  went 1102/0. These suites include the commit's new default-policy
  end-to-end hybrid handshake (`src/test/handshake_server_scenarios.zig:10070`),
  the HRR matrix (`:10208`), and the wire goldens pinned to classical.
- Everything else is reasoned from source and marked as such. No PoCs were
  written (role boundary); no finding below needs one to be believed, and none
  meets the bar for a scoped `whitehat-hacker` hunt — see the handoff note.

## Direct answer to the threat model: where the downgrade paths are

With `hybrid = .recommended` (client) and `hybrid_groups =
capabilities.recommended_server_groups` (server), the engine selects classical
X25519 in exactly these shapes (all reasoned from source; selection logic at
`src/handshake_core.zig:2863-2900`):

1. **Server selects X25519 in a plain ServerHello although the client shared
   X25519MLKEM768.** Accepted silently. `validateServerHelloOffer`
   (`src/handshake_core.zig:763-775`) only requires the selected group to be in
   the client's offered `supported_groups`, and X25519 is always offered
   (`src/client_hello.zig` `include_x25519`). This is RFC 10024's documented
   "a hybrid offer still permits classical key exchange" semantics — the
   downgrade is *allowed by design* and is only *detectable*, via
   `negotiatedGroup()` (see Finding 3 for the detection gap at this commit).
2. **Client shares only `secp384r1_mlkem1024`.** The default server list omits
   that group, so the client gets silent classical X25519 — no HRR, no error
   (Finding 2).
3. **Client advertises a server-listed hybrid group but shares only classical
   shares.** `Server.selectedGroup()` returns null by design
   (`src/handshake_core.zig:2873-2877`), the server sends HRR for the hybrid
   group (`preferredRetryGroup`, `:2883-2897`), and the client must produce the
   hybrid share in ClientHello2 or abort. **No classical fallback here — this
   is the anti-downgrade working as intended.**
4. Every other failure (wrong share length, non-canonical ML-KEM
   encapsulation key, low-order ECDH point, duplicate/unknown groups, CH2
   mutations, second HRR) **errors out**. I found no silent-fallback path
   beyond shapes 1 and 2.

Scope note: the `.recommended` default lives at the adapter Config layer
(`src/ClientHandshake.zig:343`, `src/ServerHandshake.zig:137`); the bare
`handshake_core.Client.init` still defaults `hybrid = .empty`
(`src/handshake_core.zig:408`), so direct-core consumers opt in explicitly.
Everything below assumes the shipped defaults.

An active MitM cannot strip the hybrid offer from ClientHello: CH1 is bound
into the transcript (and, after HRR, as `message_hash(CH1)`,
`src/handshake_core.zig:20-38`), so tampering fails at Finished. The residual
downgrade attacker is therefore (a) a *server* that legitimately chooses
classical (shape 1), or (b) a network attacker that makes hybrid handshakes
fail (large-ClientHello intolerance) and counts on the caller not checking the
negotiated group. Both are caller-detectable only through the new API — which
is where the findings bite.

## Findings

### Low — Core-layer HRR acceptance skips the RFC 8446 §4.1.4 group checks

**Evidence (reasoned from source).** The public core
(`src/root.zig:46` exports `handshake_core`) accepts a HelloRetryRequest in
`Client.acceptHelloRetryRequestStaged` (`src/handshake_core.zig:1163-1213`)
with only `validateRetryGroup` (`:1215-1229`) as the group gate. For classical
groups that function is `.x25519, .secp256r1, .secp384r1 => {}` — it checks
neither that the group was in the ClientHello's `supported_groups` nor that
the client did not already share it. Both §4.1.4 checks exist, but only one
layer up, in the record adapter's `validateHrrOffer`
(`src/ClientHandshake.zig:1058-1072`: `offer.groups.contains(group)` else
`UnsupportedKeyShareGroup`; `offer.key_shares.contains(group)` else
`IllegalParameter`). The adapter always runs it before the core call
(`src/ClientHandshake.zig:789` precedes `:794`), so all shipped record-layer
paths are correct; the engine even has the adapter-level test
"processHelloRetryRequest: rejects already-offered key_share group". But the
core test "handshake core phases: rejected HelloRetryRequest is retry-safe"
(`src/test/handshake_core_phases.zig:130-162`) enshrines the core accepting
HRR(`.secp256r1`) immediately after CH1 shared P-256 — the already-shared
case the RFC says MUST be rejected — so the divergence is codified, not
accidental.

**Impact sketch.** A direct-core consumer (the QUIC-style, own-record-layer
use the module docs advertise, `src/handshake_core.zig:5-8`) that trusts the
core to police HRR can be steered to: (a) re-send a share for an
already-shared group — cryptographically useless to the attacker because the
transcript binds the HRR, but a MUST violation; (b) on a
`crypto-approved-only` build, accept HRR(`.x25519`) and emit a ClientHello2
carrying an X25519 share the FIPS-narrowed build never advertises — the
subsequent ServerHello(x25519) is then rejected by
`validateServerHelloOffer` because `offer.groups` lacks it, so **no
non-approved key agreement completes**, but a policy-prohibited share already
went on the wire. Impact ceiling is low precisely because
`validateServerHelloOffer` re-binds the final ServerHello to the original
offer (`src/handshake_core.zig:763-775`).

**Fix direction.** Move the two checks into
`acceptHelloRetryRequestStaged` next to `validateRetryGroup` (the `waiting`
binding there already carries `offer.groups` and `offer.key_shares`); the
adapter check then becomes redundant but harmless. Amend the
`handshake_core_phases.zig:130-162` test to use an advertised-but-unshared
group for its accepted-HRR leg.

**Suggested validation.** New core test: CH1 sharing P-256, then
`acceptHelloRetryRequest` with group `.secp256r1` must fail
`IllegalParameter`; HRR for a group absent from CH1's `supported_groups` must
fail `UnsupportedKeyShareGroup`; both must leave the phase and transcript
untouched (the existing retry-safe shape). No `whitehat-hacker` hunt needed —
the attack value is nil and the proof is a unit test.

### Low — `recommended_server_groups` omits `secp384r1_mlkem1024`; docs claim "every group the backend implements"; 1024-only clients silently land classical

**Evidence (reasoned from source, claim text from the commit).**
`capabilities.recommended_server_groups` (`src/capabilities.zig:412-421`)
contains only `x25519_mlkem768` and `secp256r1_mlkem768`, while
`all_groups` (`src/capabilities.zig:55-62`) shows libcrypto backends implement
`secp384r1_mlkem1024`. The commit message, CHANGELOG, and
`docs/content/_index.md` all say the default is "every group the backend
implements". Selection consequence: `Server.selectedGroup()`
(`src/handshake_core.zig:2863-2881`) loop 1 finds no share for the two 768
groups, loop 2 (the HRR-forcing "offered but unshared" rule) only iterates
`self.hybrid_groups`, so a client that shares *only* `secp384r1_mlkem1024`
(plus a classical share) gets X25519 from the classical loop — no HRR, no
error, and no signal except `negotiatedGroup()`. The exclusion is
structurally forced, not an oversight: including the group would make
`ServerConfig.validate` fail for every server without a P-384 keypair
(`src/ServerHandshake.zig:143-148` via `capabilities.requiresP384`), so the
default cannot simply grow.

**Impact sketch.** A client whose policy is "ML-KEM-1024 hybrid only" (the
CNSA-2.0-flavored profile) negotiates silently classical against a default
server of this library. Narrow, but it is exactly the "believes it has
post-quantum, gets classical" belief this commit is trying to kill, and the
shipped text overclaims the coverage.

**Fix direction.** Documentation: say "the two ML-KEM-768 hybrid groups" in
the commit-described surfaces (CHANGELOG, `_index.md`, the
`recommended_server_groups` doc comment), and name the consequence —
1024-only clients get classical unless the server opts into the group with a
P-384 keypair. No code change is viable under the current
`requiresP384`-at-config-time rule.

**Suggested validation.** A scenario test pinning today's behavior (default
server, client sharing only `secp384r1_mlkem1024` ⇒
`negotiatedGroup() == .x25519`) so the doc text and the behavior cannot drift
apart again silently.

### Low — the commit's only downgrade-detection API is server-side and dies at `.connected`; the client has none

**Evidence (reasoned from source).** The commit adds
`ServerHandshake.negotiatedGroup()` (`src/ServerHandshake.zig:377-383`), which
delegates to `Server.negotiatedGroup()` (`src/handshake_core.zig:2385-2389`).
At this commit that function reads `currentClientFlight()`
(`src/handshake_core.zig:3740-3749`), which matches only the in-flight phases
— there is no `.connected` arm — so the group is observable **only between
`acceptClientHello` and handshake completion**. After `.connected`, and after
`extractEstablished` (`src/EstablishedSession.zig:77` has no group field), the
API returns null — indistinguishable from "before selection". The doc comment
says only "or null before it has one". On the client there is **no** group
query at all at this commit: `ClientHandshake` has no `negotiatedGroup()`, and
`handshake_core.Client` has none either (the `ServerFlight` carries no group
field at HEAD). So a *client* application that believes it has post-quantum
key exchange cannot ask; a *server* application can ask only mid-handshake.

**Impact sketch.** The advertised mitigation for shape-1 downgrade ("an
application can refuse a classical connection", commit message) works in the
narrow window; anything that audits or policy-checks the connection later
(post-handshake, post-extraction, in `tls-std`'s `Info`) gets null and may
misread it. This is an API-completeness gap, not a state-machine flaw.

**Status.** The uncommitted working tree fixes exactly this (`.connected`
arm, `group` threaded into `Connected`/`EstablishedSession`, client-side
`negotiatedGroup()`, `tls-std` `Info.group`/`ServerEngine.negotiatedGroup()`).
Recommendation: land it as its own commit and mention the pre-fix window in
its message. Reviewed here so the gap is attributed to c722a52, not lost.

### Informational — HRR cookie is borrowed into core retry state across two public calls

**Evidence (reasoned from source).** `acceptHelloRetryRequest` stores
`parsed.cookie` — a slice of the caller's HRR message buffer — in the retry
phase (`src/handshake_core.zig:307`, populated at `:1209`), and
`sendClientHello2` echoes it later (`:1264-1277` via `encodeRetry`'s
`writeCookie`, `src/client_hello.zig:712-720`). The lifetime is documented
only on the parse struct (`src/server_hello.zig:92-103`). The record adapter
is safe (one live buffer spans both calls, `src/ClientHandshake.zig:794-802`);
a direct-core caller that reuses or frees the HRR buffer between the two
calls echoes stale bytes as the cookie. Caller-misuse class consistent with
the engine's borrow-everything model, but the two-call span makes it easier
to get wrong than the single-call borrows elsewhere. Fix direction: document
the borrow on `acceptHelloRetryRequest`, or bound-copy the cookie in the
retry state (a fixed 256-byte cap rejects absurd cookies and removes the
span).

## Things checked but not findings

- **Forced-HRR loops / CH2 steering (server).** `validateRetryClientHello`
  (`src/handshake_core.zig:2790-2798`) binds CH2 to CH1 with
  `retryClientHelloDigest` (`:3797-3821`; SNI, ALPN, suites, signature
  schemes, PSK modes, record_size_limit, supported_groups bitmask, session
  id), rejects early data, enforces PSK continuity
  (`enforceRetryPskContinuity`, `:3874-3900`), and
  `validateRetryKeyShare` (`:2800-2815`) requires exactly one share, for the
  HRR-selected group. A third ClientHello mismatches the digest →
  `IllegalParameter`. Per-connection HRR cost is bounded to one round trip;
  no loop.
- **Transcript collapse.** `resetTranscriptForHrr`
  (`src/handshake_core.zig:20-38`) is textbook §4.4.1 on both roles; the
  client peeks the correct suite's buffered digest before collapsing
  (`:1183-1201`). A second HRR is rejected (`:1171`). The server never issues
  cookies (no cookie parameter on `encodeHelloRetryRequest`), so no
  cookie-based state confusion exists server-side.
- **Peer selecting an unshared/unoffered group (client).**
  `validateServerHelloOffer` (`src/handshake_core.zig:763-775`) requires the
  group in the offered set; the offered-but-not-shared hybrid case dies in
  `deriveSharedSecret`'s `.kem` arm (`kem_key == null` →
  `UnexpectedMessage`); after a valid HRR the SH group must equal the retry
  group. `deriveClassicalSecret` and both parsers re-check exact lengths and
  SEC1 prefixes, so no group-tag confusion (hybrid shares are captured only
  under their own tag, `src/client_hello.zig:1780-1796`;
  `src/server_hello.zig:546-560`).
- **`peer_share_storage` / `retainPeerShare` bounds.** Storage is exactly
  sized (`peer_share_storage_len`, `src/handshake_core.zig:1914`) for the
  parser's max output (3 classical fixed-size + ≤3 hybrid ≤1665 B + tags);
  `peer_shares` is `[6]`; duplicates are rejected at parse
  (`src/client_hello.zig:1757-1796`), so `PeerShareStorageTooSmall` is
  unreachable from wire input. The stack buffer staged in
  `processClientHelloMessage` is detached before commit
  (`src/ServerHandshake.zig:645-646`: `peer_share_storage = &.{}`,
  `peer_share_count = 0`), and every reader (`retainPeerShares`,
  `deriveSharedSecret` guard `src/handshake_core.zig:3120`,
  `selectedGroup`'s phase gate `:2864`) is inert afterwards — the dangling
  per-entry slices are unreachable. Latent footgun if a future reader ignores
  the count, not a live bug.
- **ML-KEM specifics.** Encapsulation-key canonicality (FIPS 203 §7.2 modulus
  check) runs before provider import (`src/mlkem.zig:68-98`), exact composite
  share lengths are enforced in `hybrid_kex.encapsulate`/`decapsulate`
  (`src/hybrid_kex.zig:94-152, 156-207`), decapsulation failure is FIPS 203
  implicit rejection (garbage secret → Finished mismatch, pinned by the
  "cannot ignore a tampered ciphertext" test), and the all-zero X25519 /
  identity-element check is enforced inside the backend on every path that
  derives (`baskingspot/crypto@47f47b3`: `src/backend_openssl.zig:262-263`,
  `src/backend_native.zig:82,291`) — no error path in `hybrid_kex` skips it,
  since `deriveClassicalSecret` is on the only classical-derivation route.
- **`recommended_server_groups` / `HybridPolicy.recommended` mutation.**
  `pub const` slices over const anonymous arrays (`src/capabilities.zig:375,
  412`); the element type is const, so no mutation path exists, and the
  server list is re-validated at every `acceptClientHello`
  (`src/ServerHandshake.zig:621`), so even caller-side slice retargeting is
  caught at handshake time.
- **Narrow-type arithmetic (#72 class).** Checked every bounds computation in
  the touched parser paths (`parseKeyShare`, `parseSupportedGroups`,
  `PskOfferIter`, `retainPeerShare`, `validateRetryKeyShare`,
  `baseExtensionsLen`, HRR cookie parse): all additions are performed in
  `usize` or against pre-widened values. No new instances.
- **Key freshness.** CH1 generates a fresh ML-KEM keypair per policy
  (`prepareHybrid`, `src/handshake_core.zig:1001-1017`); CH2 regenerates for
  the retry group and deinits (frees + zeroizes) the old handle
  (`:1249-1255`, `prepareRetryHybrid` at `:1745-1756`); the classical
  ephemeral is shared between the standalone and hybrid shares of the same
  group deliberately, with the RFC 10024 rationale in the comment.
- **Secret lifetime on the new paths.** Hybrid shared-secret scratch is
  zeroized on all exits (`src/handshake_core.zig:3021-3022`, plus the
  `secureZero` defers in `src/hybrid_kex.zig`); HRR wipes a pending
  early-data secret in both staged and committed state
  (`src/handshake_core.zig:2969-2973`).
- **Alert mapping.** Every new attacker-reachable error maps to the
  RFC-correct alert (`MalformedKeyShare`, `IdentityElement`,
  `DuplicateKeyShare`, `UnsupportedKeyShareGroup` → `illegal_parameter`;
  unreachable internal states → `internal_error`), exhaustive switch, no
  fall-through (`src/alert.zig:120-300`).
- **HRR-for-downgrade against a default client is impossible.** The default
  client shares everything it advertises, so any HRR either names an
  already-shared group (rejected, `src/ClientHandshake.zig:1071`) or an
  unadvertised one (rejected, `:1070`). HRR is functionally dead for the
  default policy; it engages only for `initial_key_share = null` callers, as
  documented.

## Validation performed

| Command | Result |
| --- | --- |
| `zig build test -Dcrypto=native --summary all` | 332 passed, 0 failed, 6 skipped (of 338) |
| `zig build test -Dcrypto=openssl --summary all` | 1102 passed, 0 failed, 9 skipped (of 1111) |

Both against the working tree at `c722a52` plus the uncommitted diff then
present (see the caveat; source citations are HEAD-exact regardless). These
cover the commit's new default-policy end-to-end hybrid handshake, the HRR
matrices, and the classical-pinned wire goldens. No mutation testing was done
(no code change to revert); no PoCs written per role boundary.

## Residual risks / handoff

- Nothing here meets the `whitehat-hacker` bar: the one code-level gap
  (Finding 1) has nil attack value in all traced paths and is provable with a
  unit test, not a hunt. If a hunt is wanted anyway, the scope would be
  "HRR state confusion against the public `handshake_core.Client` with a
  caller-managed record layer" — attack class: protocol state machine;
  surface: `acceptHelloRetryRequest`/`sendClientHello2`; trust boundary:
  direct-core consumer.
- The dirty working tree should land its `negotiatedGroup`-everywhere work
  before the next release, or Finding 3 ships.
- Doc overclaim ("every group the backend implements") is in three shipped
  places and should be corrected with the Finding 2 note.
