# Implementation review: c722a52 — RFC 10024 hybrid default on both roles

Reviewed commit: `c722a52` ("kex: default to X25519MLKEM768 on both roles"), HEAD of
`main`. Line numbers are commit-relative; where the working tree differs I say so
(see "Working tree is dirty" at the end — there is uncommitted follow-up work on top
of this commit that changes `handshake_core.zig`, `ServerHandshake.zig`,
`ClientHandshake.zig`, `EstablishedSession.zig`, `tls-std`, and
`handshake_server_scenarios.zig`).

Verification was done in a scratch `git worktree` at `c722a52` (created and removed;
the repo was not touched). Gates I ran at the commit:

- `zig build test -Dcrypto=openssl` — 1101 passed, 0 failed, 9 skipped.
- `zig build test -Dcrypto=openssl -Dcrypto-approved-only=true` — 1050 passed, 0
  failed, 60 skipped (approved-only resolves both defaults to classical, as claimed).
- `zig build test -Dcrypto=native` — 338 + 13 + 10 tests, all passed (native runs the
  default-policy end-to-end test).
- `integrations/tls-std`: `zig build test` — 49 passed. `integrations/tls-nonblocking`:
  `zig build test` — 68 passed.
- `ziglint` on every file the commit touched — clean. `zig fmt --check src/
  integrations/` — clean.

The commit as committed is green on every row I ran. The findings below are about the
API contract it advertises, its documentation, and its test coverage — not about
compilation or suite status.

---

## Required fixes

### R1 (blocker): `negotiatedGroup()` is null exactly where the docs tell you to read it

`src/ServerHandshake.zig:376-381` adds the public accessor with the contract "The
key-exchange group the handshake settled on, or null before it has one," and
`docs/content/_index.md` + `PRODUCTION_READINESS.md:41` document the use case: "A
server reads the group it settled on with `negotiatedGroup()`, so an application that
must not serve classical key exchange can check it ... and close the connection."

At this commit the accessor does not survive to that state:

- Core accessor `src/handshake_core.zig:2385-2389` reads only
  `currentClientFlight()` (phases `wait_client_flight/certificate/verify/finished`)
  and `currentNegotiation()` (`wait_server_hello/wait_flight`). Both return null in
  `.connected`, and the `Connected` phase struct (`src/handshake_core.zig:2151-2157`)
  has no `group` field — `acceptClientFinished` discards `saved.selected_group`.
- `extractEstablished` (`src/ServerHandshake.zig:399` at this commit) constructs
  `EstablishedSession.init(rx, tx, suite)` with no group, so the value is lost for
  pooled/extracted servers too.
- tls-std's `ServerEngine` (the layer a real application holds after `accept`
  completes the handshake) exposes `cipherSuite()`, `selectedAlpnProtocol()`,
  `clientCertificateDer()` — not `negotiatedGroup()`. The documented workflow is not
  actionable there at all.

Why the suites stay green: the only test of the new wrapper
(`src/test/handshake_server_scenarios.zig:10091`) reads it at `.wait_client_finished`
— a state where it works. Nothing asserts it at `.connected` or after extraction.

The uncommitted working tree is the fix in progress: it adds `Server.Connected.group`,
the `.connected` arm, `Client.negotiatedGroup()`, `EstablishedSession.group`
("Survives extraction so a caller can report whether the connection was
post-quantum"), and tls-std `Info.group` / `ServerEngine.negotiatedGroup()`. That is
corroborating evidence the gap is real, not my reading of it.

Required: land that follow-up (or equivalent) as part of this change, and add the
missing assertions — group at `.connected`, after `extractEstablished`, and via
tls-std — so the advertised contract is tested in the state an application uses.

### R2: "every hybrid group the backend implements" is false, and the omission is load-bearing

The default server list `capabilities.recommended_server_groups`
(`src/capabilities.zig:412-421`) is exactly `{x25519_mlkem768, secp256r1_mlkem768}`
wherever the backend supports both — it never contains `secp384r1_mlkem1024`, even on
OpenSSL/AWS-LC/BoringSSL whose `all_groups` row implements it. That omission is
correct: the P-384 hybrid requires a P-384 keypair (`capabilities.requiresP384`,
`supportHybrid` → `error.MissingP384KeyPair`), and a default must not demand extra
key material. But seven documents claim the opposite:

- `src/capabilities.zig:407-411` ("listing every group the backend implements can
  only turn a classical connection post-quantum")
- `src/ServerHandshake.zig:134-136` ("Defaults to every group the backend implements")
- `integrations/tls-std/README.md:310`, `integrations/tls-std/src/root.zig:547-549`
- `CHANGELOG.md:40` ("defaults to every hybrid group the backend implements")
- `docs/content/_index.md:688` and `:710`
- `PRODUCTION_READINESS.md:41` ("answers every hybrid group the backend implements")

An operator who reads this believes a `secp384r1_mlkem1024`-only client is answered
by default; it is not — such a client gets HRR-to-nothing or classical fallback.
Because the omission is deliberate, say so: name the two-group list and the P-384
keypair reason in one sentence and reuse it. This is a security-relevant default;
the doc and the constant must not disagree.

### R3: the breaking-change note warns about the client out buffer only; the server's ServerHello also grew

`CHANGELOG.md:38-44` says the client hello "carries a 1216-byte ML-KEM share, so an
out buffer sized for a classical first flight fails with `error.BufferTooShort`."
True — and incomplete. A server that answers the default client emits a ServerHello
whose key_share carries the 1120-byte X25519MLKEM768 ciphertext
(`src/kex.zig:136`, server share = 1120), so `acceptClientHello`'s out buffer needs
~1.3 KB where ~90 bytes sufficed classically. The commit's own sweep proves it:
~40 server-side out buffers were doubled (`[256]→[2048]`, `[1024]→[2048]` across
`src/test/handshake_server_scenarios.zig`). A caller who sized server accept buffers
at 256 or 512 bytes hits `error.BufferTooShort` with no documented warning. Add the
server-side sentence to the CHANGELOG (the 1216 share / 1222-byte total hello growth
/ ~1215-byte hybrid ServerHello numbers are all derivable from `kex.zig:136` and
`client_hello.zig` `keySharesLen`).

---

## Should fix

### S1: the hybrid-first ordering — the commit's stated BoringSSL fix — is asserted by no test

`writeSupportedGroups`/`writeKeyShares` (`src/client_hello.zig:394-476`) now emit
hybrid entries first, and the commit message says BoringSSL breaks equipreference
ties by client order, so X25519-first handed it the classical group. No test pins
this. `client_hello.zig:1939-1946` ("supported_groups leads with the advertised
group") encodes with no hybrid groups; `ClientHandshake.zig:282` checks
`hybrid_key_shares.get(0)`, which is a separate list and order-insensitive. Reverting
both functions to hybrid-last keeps every suite green (the engine's own server picks
by `self.hybrid_groups` order, not client order, so even the in-memory default e2e
test would pass). Smallest fix: one test that encodes a hello with a hybrid share
plus classical keys and asserts the first `supported_groups` entry and the first
`key_share` entry are the hybrid group — the same byte-reading shape as the 1939
test.

### S2: the default first flight is never run against an independent peer

Every OpenSSL/AWS-LC/BoringSSL interop path pins explicit hybrid config or
`.empty`/`&.{}` (`src/test/interop.zig:926-931` client, `:1653-1654` server). The
specific wire shape this commit exists to produce — hybrid share plus x25519 plus
p256 shares, hybrid listed first, answered by the default two-group server list —
is validated only against tls's own server in memory. The PRODUCTION_READINESS row
is honest about this ("an in-memory default-policy handshake"), but given the
ordering change is motivated by *peer* behavior, one default-vs-`openssl s_server`
and one default-tls-server-vs-`s_client` interop test (asserting the negotiated
group) would close the loop cheaply.

### S3: tls-nonblocking and the C ABI got the new default with no opt-out

The CHANGELOG documents the escape hatch (`hybrid = .empty` /
`hybrid_groups = &.{}`), but `integrations/tls-nonblocking/src/Client.zig:16-46`
(Options) exposes no hybrid knob, and neither does the C ABI's client init. Callers
at those layers cannot pin classical key exchange — relevant for peers or middleboxes
that choke on ~4.3 KB hellos — except by building approved-only. Before this commit
the absence of a knob was harmless (default off); now it is a missing control. Add
the passthrough fields or document the limitation in both READMEs.

### S4: wrong byte counts in a sizing comment (and the commit message)

`integrations/tls-nonblocking/src/tests.zig:870-871` says the default share is
"1272 bytes of key_share." The share is 1216 (`src/kex.zig:136`); the key_share
entry is 1220 (adds group id + u16 length); the total hello growth is 1222 (adds the
supported_groups entry). The commit message repeats the same wrong 1272. The test's
sizing goal still holds — 14000-byte identity + ~1222 + classical overhead ≈ 15.6 KB
stays inside one 16 KiB record while overrunning the 8 KiB ring, and the error is in
the conservative direction — but the next person resizing that test will trust the
number. Fix the comment to 1216/1222. Related nit: `src/client_hello.zig:89-91`
("The group the first flight carries: X25519 by default") now describes only the
primitive encoder's default, not the engine's default first flight; one word
("encoder default" / "classical layout tests") prevents the misreading.

### S5: the stateful fuzz harness still fuzzes the classical first flight

`src/test/handshake_stateful_fuzz.zig:880-882` and `:911` pin `.hybrid = .empty` /
`hybrid_groups = &.{}` for every non-HRR scenario, so the new default surface
(hybrid-leading ClientHello1 with an initial share; server answering the default
two-group list) is not model-fuzzed — only `establishTicket` runs defaults
incidentally. This commit changed the default wire surface of the parser/state
machine; per the repo's division of labor this is `fuzz-engineer`'s to add: a
default-policy scenario (or dropping the `.empty` pins where the scenario is
indifferent).

### S6: core-layer callers silently stay classical — say it in the docs

The three-layer split is coherent with the org's layering rule and I would keep it:
`client_hello.encode` (primitive) carries no policy; the core state machines
(`handshake_core.Client/Server`, publicly exported as `tls.handshake_core`) default
`.empty`/`&.{}` with explicit `offerHybrid`/`supportHybrid` opt-ins;
`ClientHandshake`/`ServerHandshake` supply the recommended default; capi,
tls-nonblocking, and tls-std inherit it through `ClientHandshake`. But the security
motivation of this commit ("a caller that did not know about RFC 10024 got classical
X25519") applies verbatim to a caller driving the core directly, and nothing in
`docs/content/_index.md`'s hybrid section mentions that layer. One sentence — "a
caller driving `tls.handshake_core` directly stays classical until it calls
`offerHybrid(.recommended)` / `supportHybrid(&recommended_server_groups)`" — closes
the trap without changing the design.

---

## Optional

- O1: `HybridPolicy.recommended`'s fallback chain (`src/capabilities.zig:375-380`)
  never considers `secp384r1_mlkem1024`. On a hypothetical backend row supporting
  only the P-384 hybrid, the client default silently resolves to `.empty` — and the
  "tracks the backend's hybrid capability" test (`:510-518`) would still pass, because
  its `available` is defined as the same two groups the constant checks. No current
  row can trigger it (native has both 768 hybrids; approved has none). A comptime
  assert — if any hybrid group is available for a role, `recommended` is non-empty —
  makes the invariant structural instead of incidental.
- O2: of the two new capabilities tests, "recommended policy tracks the backend's
  hybrid capability" is partly self-referential (it re-derives the condition the
  constant uses); "default: recommended hybrid group is X25519MLKEM768"
  (`:529-541`) is the one that pins the shipped value and covers the approved-only
  row. Fine as-is; noted so nobody counts the first one as independent evidence.
- O3: the buffer sweep bumped some buffers that did not need it (e.g.,
  `handshake_server_scenarios.zig:784`, `out: [256]→[2048]`, in a test whose
  ClientHello comes from `encodeClientHelloForTest`, which is classical — the
  ServerHello stays ~90 bytes). Harmless, but it obscures which call sites actually
  exercise the hybrid default; a reader cannot tell which doublings were
  load-bearing.

## What is good

- The comptime resolution is sound and verified on every row: `recommended` and
  `recommended_server_groups` are container-level `if` chains over
  `supportsHybridGroup`, which reads only comptime `Profile` data; declarations are
  order-independent, no forward-reference hazard, and the approved-only row provably
  resolves to `.empty`/`&.{}` (suite green, and the "default:" test asserts both
  lists empty under `approved_only`).
- Length arithmetic in `client_hello.zig` is order-independent (`groupCount`,
  `keySharesLen`), so the reorder carries no capacity risk; classical hellos are
  byte-identical (wire goldens pass pinned classical).
- The pins that must stay classical are all justified in place with real reasons:
  wire goldens (ML-KEM key from the backend RNG is not byte-reproducible), bench
  replay fixtures (transcript reproducibility), RFC 8448 record protection.
- `acceptClientHello` re-validates hybrid policy at accept time
  (`processClientHelloMessage`), so a caller who skipped `ServerConfig.validate`
  still gets `InvalidHybridPolicy`/`MissingP384KeyPair` before wire I/O.
- Server group selection keeps the no-silent-downgrade property: a client that
  advertises a hybrid group without sharing it gets HRR, not classical
  (`selectedGroup` second loop), and the default server needs no P-384 keypair.
- The client's `kem_key` lifecycle (generate on `prepareHybrid`, `deinit` wipes) is
  unchanged and correct now that the path is default.
- Readiness/CHANGELOG were updated in the same change, per the spine rule.

## Working tree is dirty — relevant to the parent

The working tree has uncommitted changes on top of c722a52 (the R1 fix plus
`Client.negotiatedGroup()`, `EstablishedSession.group`, tls-std `Info.group`).
Two things to carry forward:

1. The WIP test "client reports a classical group when the server declines the
   hybrid" (`src/test/handshake_server_scenarios.zig:10108-10133` in the working
   tree) pins `.x25519` at both assertions. On the approved-only build the default
   client sends a P-256 first flight (no X25519), so the server settles
   `secp256r1` and the test fails. I reproduced this:
   `zig build test -Dcrypto=openssl -Dcrypto-approved-only=true` on the dirty tree
   fails exactly there ("expected .x25519, found .secp256r1"), while the same
   command at c722a52 in a clean worktree passes. Guard it on
   `capabilities.supportsGroup(.server, .x25519)` (or assert the first-flight
   group conditionally) before it lands.
2. My line numbers above are commit-relative; the WIP shifts `handshake_core.zig`
   and `ServerHandshake.zig` by a handful of lines.

## Verdict

Accept with required fixes. The substance of the commit — hybrid default on both
roles, the ordering change, the approved-only fallback — is correct, green on every
backend row I ran, and consistent with the project's layering. But it ships a public
accessor whose documented contract fails in the connected state (R1, already being
fixed in the working tree — land it with tests), and its documentation states a
server default the constant deliberately does not implement (R2) and omits the
server-side buffer-growth warning (R3). S1/S2 are the coverage gaps I would not
let linger: the ordering fix and the default-vs-real-peer flight are the two claims
with no test behind them.
