# Consumer gate: 2026-12-25

Project status lives in [PRODUCTION_READINESS.md](../../../../PRODUCTION_READINESS.md).
This record binds one `tls` candidate to the consumer revisions that built and
tested it.

## Inputs

- Candidate: `de4fb15d0db37ddc1456686ea11991f8dcce8e6c` (`release: v0.11.0`).
- Package hash: `tls-0.11.0-nf2MKBkiPQCR8c0qXECYjOnISsxo3Cq6yLgdjH29jRG2`.
- handoff: `86a9b0d30f76e4cb13401fad7b1c851a7fcef126` (`deps/tls-0.11.0`, private `planetscale/handoff`).
  Its `tls` pin changed from v0.10.0 to the candidate; rollback pin is
  `tls-0.10.0-nf2MKJomOgBnd2dXsatfVa6BDlaHuNnRk_ITS12eImoR`.
- z53: `decc2c671c43c4cb0d1639525878108126e1dbaa` (`deps/tls-0.11.0`, public `mattrobenolt/z53`).
  Its `tls` pin changed from v0.9.0 to the candidate; rollback pin is
  `tls-0.9.0-nf2MKDpSNQC7-pcDgLDQNVgtv53KKXv2O271xtO_FAmw`.
- Host: launchpad, Linux aarch64, Zig 0.17.1. handoff uses its AWS-LC
  devshell profile; z53 uses OpenSSL 3.5.9.

## Run

`just qualify-candidate de4fb15d0db37ddc1456686ea11991f8dcce8e6c 86a9b0d30f76e4cb13401fad7b1c851a7fcef126 decc2c671c43c4cb0d1639525878108126e1dbaa zig-out/consumer-gate/20261225-launchpad-de4fb15`

The gate archived the candidate, replaced each consumer's direct `tls` pin,
and replayed the consumer-owned commands in isolated clones.

| Consumer | Command | Result |
| --- | --- | --- |
| handoff | `just test` | passed |
| handoff | `zig build && zig build -Doptimize=ReleaseFast && zig build -Dmode=plaintext && zig build -Doptimize=ReleaseFast -Dmode=plaintext` | passed |
| z53 | `just test` | passed |

Result: green, qualification full, no gaps.

The full `run.json`, consumer records, and command logs were generated under
`zig-out/consumer-gate/20261225-launchpad-de4fb15/` on the run host and were
not committed. handoff is private; its source and logs stay in its repository.
This record covers consumer compatibility for this candidate, not performance,
resource, or deployment qualification.
