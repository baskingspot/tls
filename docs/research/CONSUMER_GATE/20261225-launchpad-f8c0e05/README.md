# Consumer gate: 2026-12-25 (v0.11.1)

Project status lives in [PRODUCTION_READINESS.md](../../../../PRODUCTION_READINESS.md).
This record binds one `tls` candidate to the consumer revisions that built and
tested it.

## Inputs

- Candidate: `f8c0e056e91842d20bea669731ed3bc3948ba1d0` (`v0.11.1`).
- Package hash: `tls-0.11.1-nf2MKHkjPQA0dBWfzsobRsokO1V-AMhffQ6GYp0qXxz6`.
- handoff: `c37657b77f23c46949e5bec39288eed8db302e1b` (`deps/tls-0.11.0`, private `planetscale/handoff`).
  Its `tls` pin is v0.11.0; rollback pin is
  `tls-0.11.0-nf2MKBkiPQCR8c0qXECYjOnISsxo3Cq6yLgdjH29jRG2`.
- z53: `ae6310c694b8eb7df9131fc5a3333b5cddcfdec8` (`deps/tls-0.11.0`, public `mattrobenolt/z53`).
  Its `tls` pin is v0.11.0; rollback pin is
  `tls-0.11.0-nf2MKBkiPQCR8c0qXECYjOnISsxo3Cq6yLgdjH29jRG2`.
- Host: launchpad, Linux aarch64, Zig 0.17.1. handoff uses its AWS-LC
  devshell profile; z53 uses OpenSSL 3.5.9.

## Run

`just qualify-candidate f8c0e056e91842d20bea669731ed3bc3948ba1d0 c37657b77f23c46949e5bec39288eed8db302e1b ae6310c694b8eb7df9131fc5a3333b5cddcfdec8 zig-out/consumer-gate/20261225-launchpad-f8c0e05`

| Consumer | Command | Result |
| --- | --- | --- |
| handoff | `just test` | passed |
| handoff | `zig build && zig build -Doptimize=ReleaseFast && zig build -Dmode=plaintext && zig build -Doptimize=ReleaseFast -Dmode=plaintext` | passed |
| z53 | `just test` | passed |

Result: green, qualification full, no gaps.

The full `run.json`, consumer records, and command logs were generated under
`zig-out/consumer-gate/20261225-launchpad-f8c0e05/` on the run host and were
not committed. handoff is private; its source and logs stay in its repository.
This record covers consumer compatibility for this candidate, not performance,
resource, or deployment qualification.
