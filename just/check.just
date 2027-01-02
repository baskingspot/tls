[doc("Unit tests (debug)")]
[group("check")]
test:
    zig build test -Dcrypto=openssl --summary all

[doc("Unit tests (safe): the option matrix, because lazy analysis hides code that only instantiates in release modes")]
[group("check")]
test-safe:
    zig build test -Dcrypto=openssl -Doptimize=safe --summary all

[doc("Unit tests (fast)")]
[group("check")]
test-fast:
    zig build test -Dcrypto=openssl -Doptimize=fast --summary all

[doc("The per-version gate: the debug, safe, and fast test suites")]
[group("check")]
check: test test-safe test-fast check-crypto-consumer-configure

[doc("Compile-only gate on the support tier: x86_64-linux, aarch64-linux, and aarch64-macos")]
[group("check")]
check-baseline:
    just check-target x86_64-linux
    just check-target aarch64-linux
    just check-target aarch64-macos

[doc("Compile the test binary for one target without running it")]
[group("check")]
check-target TARGET:
    zig build check -Dcrypto=native -Dtarget={{ TARGET }}

[doc("Configure a libcrypto consumer that has no libssl pkg-config module (#253)")]
[group("check")]
check-crypto-consumer-configure:
    ./scripts/check-crypto-consumer-configure.sh

[doc("Test native primitives, handshakes, and conformance; verify that the test binary has no libcrypto linkage")]
[group("check")]
check-native:
    #!/usr/bin/env bash
    set -euo pipefail
    zig build test -Dcrypto=native --summary all
    zig build test -Dcrypto=native -Doptimize=safe --summary all
    zig build test -Dcrypto=native -Doptimize=fast --summary all
    zig build test -Dcrypto=openssl -Dcpu=baseline --summary all
    zig build test -Dcrypto=native -Dcpu=baseline --summary all
    zig build test-bin --summary all
    if [ "$(uname -s)" = Linux ]; then
        linkage=$(ldd zig-out/bin/test 2>&1 || true)
    else
        linkage=$(otool -L zig-out/bin/test 2>&1 || true)
    fi
    printf '%s\n' "$linkage"
    if printf '%s\n' "$linkage" | grep -E 'libcrypto|libssl'; then
        echo "native test binary links a libcrypto-family library" >&2
        exit 1
    fi
    zig build example-in_memory_handshake -Dcrypto=native --summary all
    if [ "$(uname -s)" = Linux ]; then
        zig build test-native-oracle -Dnative-oracle --summary all
    fi
    zig build example-tcp_loopback -Dcrypto=native --summary all
    if [ "$(uname -s)" = Linux ]; then
        zig build example-epoll_pingpong -Dcrypto=native --summary all
        zig build example-iouring_pingpong -Dcrypto=native --summary all
    fi
    just conformance/ci-native

# Run the whole libcrypto `test` step, not one filtered target. Zig 0.17's
# Maker/Fuzz.zig can return success after a mutation-time failure, so the
# wrapper gates on its diagnostics and crash artifact as well as the exit code.
[doc("Fuzz every libcrypto target for RUNS iterations under safe mode")]
[group("dev")]
fuzz $RUNS="1000":
    CRYPTO=openssl OPTIMIZE=safe scripts/run-fuzz.sh

[doc("Fuzz the native-reachable targets for RUNS iterations under safe mode")]
[group("dev")]
fuzz-native $RUNS="1000":
    CRYPTO=native OPTIMIZE=safe scripts/run-fuzz.sh

[doc("Fuzz the native differential X.509 tests against a libcrypto oracle under safe mode")]
[group("dev")]
fuzz-native-oracle $RUNS="1000":
    CRYPTO=native OPTIMIZE=safe FUZZ_TARGET=test-native-oracle FUZZ_OUTPUT_DIR=zig-out/fuzz-native-oracle scripts/run-fuzz.sh

[doc("Check unit and handshake-replay ownership with Linux Memcheck")]
[group("check")]
check-memory $OUTPUT="":
    @scripts/check-memory.sh "$OUTPUT"

[doc("Build, test, benchmark-smoke, and tlsfuzzer-smoke with AWS-LC libcrypto")]
[group("check")]
check-backend-aws-lc:
    #!/usr/bin/env bash
    set -euo pipefail
    aws_lc_pkg_config_path="${TLS_AWS_LC_PKG_CONFIG_PATH:-}"
    if [ -z "$aws_lc_pkg_config_path" ]; then
        aws_lc_dev=$(nix build --no-link --print-out-paths nixpkgs#aws-lc.dev)
        aws_lc_pkg_config_path="$aws_lc_dev/lib/pkgconfig"
    fi
    aws_lc_include_dir=$(PKG_CONFIG_PATH="$aws_lc_pkg_config_path" pkg-config --variable=includedir aws-lc)
    aws_lc_lib_dir=$(PKG_CONFIG_PATH="$aws_lc_pkg_config_path" pkg-config --variable=libdir aws-lc)
    cache_dir=$(mktemp -d)
    log=$(mktemp)
    trap 'rm -rf "$cache_dir" "$log"' EXIT
    PKG_CONFIG_PATH="$aws_lc_pkg_config_path" zig build test -Dcrypto=aws-lc --summary all --verbose --cache-dir "$cache_dir" 2>&1 | tee "$log"
    PKG_CONFIG_PATH="$aws_lc_pkg_config_path" zig build bench-bin -Dcrypto=aws-lc --summary all --verbose --cache-dir "$cache_dir" 2>&1 | tee -a "$log"
    PKG_CONFIG_PATH="$aws_lc_pkg_config_path" zig build bench -Dcrypto=aws-lc --cache-dir "$cache_dir" -- --filter 'BenchmarkRecordEncryptPrepared/TLS_AES_128_GCM_SHA256/1350' --count=1 --benchtime=1x --no-env
    PKG_CONFIG_PATH="$aws_lc_pkg_config_path" zig build example-in_memory_handshake -Dcrypto=aws-lc --summary all --cache-dir "$cache_dir"
    (cd conformance && PKG_CONFIG_PATH="$aws_lc_pkg_config_path" zig build -Dcrypto=aws-lc --summary all --verbose --cache-dir "$cache_dir/conformance") 2>&1 | tee -a "$log"
    (cd conformance && PKG_CONFIG_PATH="$aws_lc_pkg_config_path" uv run pytest -q tests/test_tls13.py)
    grep -F -- "-I$aws_lc_include_dir" "$log" >/dev/null || {
        echo "AWS-LC include path was not used: $aws_lc_include_dir" >&2
        exit 1
    }
    grep -F -- "-L$aws_lc_lib_dir" "$log" >/dev/null || {
        echo "AWS-LC library path was not used: $aws_lc_lib_dir" >&2
        exit 1
    }

[doc("Build, test, benchmark-smoke, and tlsfuzzer-smoke with BoringSSL libcrypto")]
[group("check")]
check-backend-boringssl:
    #!/usr/bin/env bash
    set -euo pipefail
    boringssl_pkg_config_path="${TLS_BORINGSSL_PKG_CONFIG_PATH:-}"
    if [ -z "$boringssl_pkg_config_path" ]; then
        echo "TLS_BORINGSSL_PKG_CONFIG_PATH is not set; run this in the boringssl dev shell" >&2
        exit 1
    fi
    boringssl_include_dir=$(PKG_CONFIG_PATH="$boringssl_pkg_config_path" pkg-config --variable=includedir libcrypto)
    boringssl_lib_dir=$(PKG_CONFIG_PATH="$boringssl_pkg_config_path" pkg-config --variable=libdir libcrypto)
    cache_dir=$(mktemp -d)
    log=$(mktemp)
    trap 'rm -rf "$cache_dir" "$log"' EXIT
    PKG_CONFIG_PATH="$boringssl_pkg_config_path" zig build test -Dcrypto=boringssl --summary all --verbose --cache-dir "$cache_dir" 2>&1 | tee "$log"
    PKG_CONFIG_PATH="$boringssl_pkg_config_path" zig build bench-bin -Dcrypto=boringssl --summary all --verbose --cache-dir "$cache_dir" 2>&1 | tee -a "$log"
    PKG_CONFIG_PATH="$boringssl_pkg_config_path" zig build bench -Dcrypto=boringssl --cache-dir "$cache_dir" -- --filter 'BenchmarkRecordEncryptPrepared/TLS_AES_128_GCM_SHA256/1350' --count=1 --benchtime=1x --no-env
    PKG_CONFIG_PATH="$boringssl_pkg_config_path" zig build example-in_memory_handshake -Dcrypto=boringssl --summary all --cache-dir "$cache_dir"
    (cd conformance && PKG_CONFIG_PATH="$boringssl_pkg_config_path" zig build -Dcrypto=boringssl --summary all --verbose --cache-dir "$cache_dir/conformance") 2>&1 | tee -a "$log"
    (cd conformance && PKG_CONFIG_PATH="$boringssl_pkg_config_path" uv run pytest -q tests/test_tls13.py)
    grep -F -- "-I$boringssl_include_dir" "$log" >/dev/null || {
        echo "BoringSSL include path was not used: $boringssl_include_dir" >&2
        exit 1
    }
    grep -F -- "-L$boringssl_lib_dir" "$log" >/dev/null || {
        echo "BoringSSL library path was not used: $boringssl_lib_dir" >&2
        exit 1
    }

[doc("Run AWS-LC and BoringSSL tests against the devshell libcrypto builds")]
[group("check")]
check-backends:
    #!/usr/bin/env bash
    set -euo pipefail
    aws_lc_pkg_config_path="${TLS_AWS_LC_PKG_CONFIG_PATH:-}"
    boringssl_pkg_config_path="${TLS_BORINGSSL_PKG_CONFIG_PATH:-}"
    if [ -z "$aws_lc_pkg_config_path" ] || [ -z "$boringssl_pkg_config_path" ]; then
        echo "run inside a tls Nix devshell" >&2
        exit 1
    fi
    cache_dir=$(mktemp -d)
    global_cache_dir=$(mktemp -d)
    trap 'rm -rf "$cache_dir" "$global_cache_dir"' EXIT
    PKG_CONFIG_PATH="$aws_lc_pkg_config_path" scripts/assert-libcrypto-family.sh aws-lc
    ZIG_GLOBAL_CACHE_DIR="$global_cache_dir" PKG_CONFIG_PATH="$aws_lc_pkg_config_path" zig build test -Dcrypto=aws-lc --summary all --cache-dir "$cache_dir/aws-lc"
    PKG_CONFIG_PATH="$boringssl_pkg_config_path" scripts/assert-libcrypto-family.sh boringssl
    ZIG_GLOBAL_CACHE_DIR="$global_cache_dir" PKG_CONFIG_PATH="$boringssl_pkg_config_path" zig build test -Dcrypto=boringssl --summary all --cache-dir "$cache_dir/boringssl"

[doc("Test the approved-algorithm profile, run a handshake in it, and reject BoringSSL and native")]
[group("check")]
check-approved-builds:
    #!/usr/bin/env bash
    set -euo pipefail
    aws_lc_pkg_config_path="${TLS_AWS_LC_PKG_CONFIG_PATH:-}"
    boringssl_pkg_config_path="${TLS_BORINGSSL_PKG_CONFIG_PATH:-}"
    if [ -z "$aws_lc_pkg_config_path" ] || [ -z "$boringssl_pkg_config_path" ]; then
        echo "run inside a tls Nix devshell" >&2
        exit 1
    fi
    cache_dir=$(mktemp -d)
    global_cache_dir=$(mktemp -d)
    log=$(mktemp)
    trap 'rm -rf "$cache_dir" "$global_cache_dir" "$log"' EXIT
    ZIG_GLOBAL_CACHE_DIR="$global_cache_dir" zig build test -Dcrypto=openssl -Dcrypto-approved-only=true --summary all --cache-dir "$cache_dir/openssl"
    ZIG_GLOBAL_CACHE_DIR="$global_cache_dir" PKG_CONFIG_PATH="$aws_lc_pkg_config_path" zig build test -Dcrypto=aws-lc -Dcrypto-approved-only=true --summary all --cache-dir "$cache_dir/aws-lc"
    # A compile alone cannot prove the profile negotiates: the errq check drives
    # a full client/server handshake and a record path under the restricted
    # table.
    ZIG_GLOBAL_CACHE_DIR="$global_cache_dir" zig build errq-alloc-check -Dcrypto=openssl -Dcrypto-approved-only=true --cache-dir "$cache_dir/openssl-errq"
    ZIG_GLOBAL_CACHE_DIR="$global_cache_dir" PKG_CONFIG_PATH="$aws_lc_pkg_config_path" zig build errq-alloc-check -Dcrypto=aws-lc -Dcrypto-approved-only=true --cache-dir "$cache_dir/aws-lc-errq"
    set +e
    ZIG_GLOBAL_CACHE_DIR="$global_cache_dir" PKG_CONFIG_PATH="$boringssl_pkg_config_path" zig build test-bin -Dcrypto=boringssl -Dcrypto-approved-only=true --cache-dir "$cache_dir/boringssl" >"$log" 2>&1
    status=$?
    set -e
    if [ "$status" -eq 0 ]; then
        echo "BoringSSL accepted the approved-only policy" >&2
        exit 1
    fi
    grep -F -- '-Dcrypto-approved-only=true is unsupported with BoringSSL' "$log" >/dev/null
    set +e
    ZIG_GLOBAL_CACHE_DIR="$global_cache_dir" zig build test-bin -Dcrypto=native -Dcrypto-approved-only=true --cache-dir "$cache_dir/native" >"$log" 2>&1
    status=$?
    set -e
    if [ "$status" -eq 0 ]; then
        echo "native accepted the approved-only policy" >&2
        exit 1
    fi
    grep -F -- '-Dcrypto-approved-only=true is unsupported with native' "$log" >/dev/null

[doc("Format all code")]
[group("check")]
fmt: fmt-zig fmt-actions fmt-just fmt-python fmt-rust
    just conformance/fmt

[doc("Format the EC2 benchmark adapter")]
[group("check")]
fmt-python:
    uv run --project bench ruff format bench/tls_bench bench/tests
    uv run --project bench ruff check --fix bench/tls_bench bench/tests

[doc("Rerun a suite N times to shake out order- and timing-dependent flakes")]
[group("check")]
flake-check N="20":
    #!/usr/bin/env bash
    set -euo pipefail
    # Compilation caches but test runs do not, so each iteration really
    # re-executes. Cheap enough to be routine: these suites are milliseconds.
    for i in $(seq 1 {{ N }}); do
        if ! zig build test > /dev/null 2>&1; then
            echo "flaked on run $i of {{ N }}" >&2
            zig build test 2>&1 | tail -20 >&2
            exit 1
        fi
    done
    echo "{{ N }} consecutive green runs"

[doc("Run every in-tree integration gate")]
[group("check")]
integrations-ci:
    just integrations/tls-nonblocking/ci
    just integrations/tls-std/ci
    if [ "$(uname -s)" = Linux ]; then just integrations/tls-ktls/ci; else echo "tls-ktls: Linux-only, skipped"; fi

[doc("Compile core and integration modules as an isolated fetched package")]
[group("check")]
distribution-ci:
    ./scripts/distribution-smoke.sh

[doc("Both macOS CI gates in one job: the integration suites and the distribution smoke")]
[group("check")]
macos-ci: integrations-ci distribution-ci

# Consumer compatibility gate (#119). tls owns candidate provenance,
# isolation, and the record; the consumers own their commands. See
# docs/research/CONSUMER_GATE.md. Consumer checkouts come from
# CONSUMER_GATE_HANDOFF_REPO / CONSUMER_GATE_Z53_REPO or --handoff-repo/
# --z53-repo.
[doc("Gate a tls candidate against the active consumer suites (handoff, z53) (#119)")]
[group("check")]
consumer-gate $TLS_REV="HEAD" $HANDOFF_REV="HEAD" $Z53_REV="HEAD" $CONSUMERS="handoff z53" $OUT_DIR="":
    #!/usr/bin/env bash
    set -euo pipefail
    args=(--tls-rev "$TLS_REV" --handoff-rev "$HANDOFF_REV" --z53-rev "$Z53_REV" --consumers "$CONSUMERS")
    if [ -n "$OUT_DIR" ]; then args+=(--out-dir "$OUT_DIR"); fi
    exec ./scripts/consumer-gate.sh "${args[@]}"

# The qualification entrypoint: refuses symbolic revisions, so a record written
# by this recipe names the exact tls and consumer commits that were tested.
[doc("Qualify a production candidate: fixed tls SHA plus fixed handoff and z53 SHAs (#119)")]
[group("check")]
qualify-candidate $TLS_SHA $HANDOFF_SHA $Z53_SHA $OUT_DIR:
    ./scripts/consumer-gate.sh --require-fixed-revisions --tls-rev "$TLS_SHA" --handoff-rev "$HANDOFF_SHA" --z53-rev "$Z53_SHA" --out-dir "$OUT_DIR"

[doc("Exercise consumer-gate guards offline without consumer builds")]
[group("check")]
consumer-gate-selftest:
    ./scripts/consumer-gate.sh --selftest

[doc("Build and run the C ABI example (libbaskingspot_tls.a + c_client.c)")]
[group("check")]
capi-ci:
    #!/usr/bin/env bash
    set -euo pipefail
    log=$(mktemp)
    trap 'rm -f "$log"' EXIT
    set +e
    zig build -Dcapi -Dcrypto=native --summary all >"$log" 2>&1
    status=$?
    set -e
    if [ "$status" -eq 0 ]; then
        echo "native accepted the C ABI build" >&2
        exit 1
    fi
    grep -F -- '-Dcapi requires a libcrypto -Dcrypto backend' "$log" >/dev/null
    zig build -Dcapi -Dcrypto=openssl --summary all
    lib=$(find zig-out -name 'libbaskingspot_tls.a' -print -quit)
    if [ -z "$lib" ]; then
        echo "libbaskingspot_tls.a not found in zig-out" >&2
        exit 1
    fi
    libdir=$(dirname "$lib")
    if command -v llvm-ar >/dev/null 2>&1; then
        archive_members=$(llvm-ar t "$lib")
    else
        archive_members=$(ar t "$lib")
    fi
    printf '%s\n' "$archive_members"
    shared_members=$(printf '%s\n' "$archive_members" | grep -E '(\.so$|\.so\.|\.dylib$)' || true)
    if [ -n "$shared_members" ]; then
        printf 'libbaskingspot_tls.a contains shared-object archive members:\n%s\n' "$shared_members" >&2
        exit 1
    fi
    # Zig's bundled linker does not inherit the Nix wrapper's implicit -L flags,
    # so libcrypto's directory is named explicitly. pkg-config is the source of
    # truth in the shell.
    crypto_libdir=$(pkg-config --variable=libdir libcrypto)
    if [ -z "$crypto_libdir" ]; then
        echo "pkg-config did not report libcrypto's libdir" >&2
        exit 1
    fi
    zig cc -o zig-out/c_client examples/c_client.c -I include \
        -L "$libdir" -L "$crypto_libdir" -lbaskingspot_tls -lcrypto -lm
    zig-out/c_client

[doc("Run deterministic examples as TLS smoke tests")]
[group("examples")]
examples-ci:
    zig build example-tcp_loopback --summary all
    zig build example-in_memory_handshake --summary all
    zig build example-epoll_pingpong --summary all
    zig build example-iouring_pingpong --summary all

[doc("Check formatting and lint (for CI)")]
[group("check")]
lint: lint-zig lint-shell lint-actions lint-just lint-markdown lint-issues lint-readme-index lint-fixtures lint-python lint-rust lint-store-paths
    just conformance/lint

[doc("Lint and type-check the EC2 benchmark adapter")]
[group("check")]
lint-python:
    uv run --project bench ruff format --check bench/tls_bench bench/tests
    uv run --project bench ruff check bench/tls_bench bench/tests
    uv run --project bench ty check bench/tls_bench
    uv lock --check --project bench

[doc("Lint markdown for status-language drift and slop references")]
[group("check")]
lint-markdown:
    #!/usr/bin/env bash
    # Status lives in PRODUCTION_READINESS.md and nowhere else. Research docs
    # describe mechanism; they must not re-assert whether something is done.
    matches=$(grep -rnE --include='*.md' --exclude-dir=rfcs -e '[Nn]ow (uses|enforces|defaults|requires|provides|supports|accepts|rejects|returns|fails|emits|includes|features|serves|offers|builds|depends|targets|relies|will|becomes)' -e '(is|are) (currently|presently|today)' -e 'this commit (has|now|will)' docs/research/) || true
    # Reject bold status-heading forms (e.g. `**Status:**`, `**State:**`,
    # `**Done:**`, `**Progress:**`, or the same without trailing colon): a
    # verdict label outside the spine. Status lives only in
    # PRODUCTION_READINESS.md. The log in docs/slop/ is deliberately out of
    # scope; it records status history and is not read as a document.
    heading_matches=$(grep -rniE --include='*.md' --exclude-dir=rfcs -e '^\*\*(status|state|done|progress):?\*\*( |$)' docs/research/ || true)
    if [[ -n "$matches" || -n "$heading_matches" ]]; then
        [[ -n "$matches" ]] && printf 'status-language drift found in research docs:\n%s\n' "$matches" >&2
        [[ -n "$heading_matches" ]] && printf 'status-heading drift found in research docs (PRODUCTION_READINESS.md is the spine and is the only doc allowed to carry status):\n%s\n' "$heading_matches" >&2
        exit 1
    fi
    # Human docs must not name or link docs/slop/. See docs/slop/README.md.
    # AGENTS.md and .pi/ are agent files and may link in.
    slop_matches=$(git grep --untracked -nE \
        -e '\]\([^)]*slop/' \
        -e 'docs/slop/' \
        -e '\.\./slop/' \
        -- '*.md' \
        ':(exclude)docs/slop/**' \
        ':(exclude)AGENTS.md' \
        ':(exclude).pi/**' || true)
    if [[ -n "$slop_matches" ]]; then
        printf 'human documents reference docs/slop/:\n%s\n' "$slop_matches" >&2
        exit 1
    fi
    echo "no status-language drift"
    echo "no human document references docs/slop/"

[doc("Reject machine-specific Nix store paths in tracked files")]
[group("check")]
lint-store-paths:
    #!/usr/bin/env bash
    set -euo pipefail
    # A store hash is only resolvable on the machine that produced it, and
    # Nix rejects fixed-output source fetches of a tree that contains one,
    # which blocks standard fetchers from consuming the repository (#131).
    # Evidence records the package name after the hash, never the hash. The
    # bare <hash>-<name> form matters as much as the /nix/store/ form: Nix
    # resolves both against the local store during the output scan. LLVM
    # anonymous symbol names (anon.<hash>.) are not store paths.
    matches=$(git grep -nE -e '/nix/store/[0-9a-z]{32}' -e '\b[0-9a-z]{32}-' -- . || true)
    if [ -n "$matches" ]; then
        printf 'machine-specific Nix store paths in tracked files:\n%s\n' "$matches" >&2
        echo "Record the package name after the hash, not the store hash (#131)." >&2
        exit 1
    fi
    echo "no machine-specific Nix store paths"

[doc("Lint research doc headings for closed-issue citations")]
[group("check")]
lint-issues:
    #!/usr/bin/env bash
    set -u
    candidates=$(grep -rEn '^## .+ — #[0-9]+' docs/research/ --include='*.md' --exclude-dir=rfcs) || true
    if [ -z "$candidates" ]; then
        echo "no active-work headings referencing issues"
        exit 0
    fi
    findings=""
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        issue=$(printf '%s' "$line" | grep -oE '#[0-9]+' | head -1 | tr -d '#')
        state=$(gh issue view "$issue" --json state --jq '.state' 2>/dev/null) || state=UNKNOWN
        if [ "$state" = "CLOSED" ]; then
            findings="${findings}${line} (issue #${issue} is CLOSED)"$'\n'
        fi
    done <<< "$candidates"
    if [ -n "$findings" ]; then
        printf 'closed-issue citations in research doc headings:\n%s' "$findings" >&2
        exit 1
    fi
    echo "no closed-issue citations in research doc headings"

[doc("Reject tracked binary fixture files")]
[group("check")]
lint-fixtures:
    #!/usr/bin/env bash
    set -euo pipefail
    matches=$(git ls-files 'tests/fixtures/*' | grep -E '\.(der|bin|sig)$' || true)
    if [ -n "$matches" ]; then
        printf 'binary fixture files are not allowed:\n%s\n' "$matches" >&2
        exit 1
    fi
    echo "no tracked binary fixture files"

[doc("Verify docs/research/README.md links match filesystem")]
[group("check")]
lint-readme-index:
    #!/usr/bin/env bash
    set -u
    readme=docs/research/README.md
    if [ ! -f "$readme" ]; then
        echo "missing $readme" >&2
        exit 1
    fi
    linked=$(mktemp)
    actual=$(mktemp)
    trap 'rm -f "$linked" "$actual"' EXIT
    grep -oE '\(([A-Za-z0-9./_-]+\.md)\)' "$readme" | sed 's|[()]||g' | sort -u > "$linked"
    find docs/research -maxdepth 1 -type f -name '*.md' ! -name 'README.md' | sed 's|^docs/research/||' | sort -u > "$actual"
    unlinked=$(comm -23 "$actual" "$linked" | sed '/^$/d')
    broken=$(comm -13 "$actual" "$linked" | sed '/^$/d')
    findings=""
    if [ -n "$unlinked" ]; then
        findings="${findings}unlinked research files (in docs/research/ but not referenced from README):"$'\n'"$unlinked"$'\n'
    fi
    if [ -n "$broken" ]; then
        findings="${findings}linked from README but missing on disk:"$'\n'"$broken"$'\n'
    fi
    if [ -n "$findings" ]; then
        printf '%s' "$findings" >&2
        exit 1
    fi
    echo "README index matches research files"
    echo "no closed-issue citations in research doc headings"

[doc("Format Zig sources")]
[group("check")]
fmt-zig:
    ziglint fmt src/ examples/ bench/ build.zig

[doc("Format the Rust benchmark harness")]
[group("check")]
fmt-rust:
    cargo fmt --manifest-path bench/rustls/Cargo.toml

[doc("Lint Zig sources: fmt --check, ziglint (the supported API surface), ast-grep (baskingspot-lint and the repo's own rules)")]
[group("check")]
lint-zig:
    ziglint fmt --check src/ examples/ bench/ tests/distribution-consumer/ build.zig
    ziglint build.zig examples bench tests/distribution-consumer $(fd --extension zig --exclude certificate_parser.zig . src)
    baskingspot-lint src
    # Every engine file under `src/`. Test-only and benchmark modules live in
    # `src/test/` and `src/bench/`, so the allocation rule needs no per-file
    # exception.
    ast-grep scan --rule rules/no-tls-owned-allocations.yml src --globs '*.zig' --globs '!src/test/**' --globs '!src/bench/**' --report-style short
    ast-grep scan --rule rules/no-c-pointer-types.yml src --globs '*.zig' --report-style short
    # std-alias rules: enforce the aliases we always want. certificate_parser.zig
    # is an upstream-derived std fork kept close to upstream, so it is excluded
    # like ziglint does.
    rc=0; for rule in rules/std-alias-*.yml; do ast-grep scan --rule "$rule" src examples bench --globs '*.zig' --globs '!src/certificate_parser.zig' --report-style short || rc=1; done; exit $rc

[doc("Lint shell scripts")]
[group("check")]
lint-shell:
    shellcheck --severity=warning scripts/*.sh bench/*.sh

[doc("Lint Rust benchmark code (rustfmt --check + clippy -D warnings)")]
[group("check")]
lint-rust:
    cargo fmt --check --manifest-path bench/rustls/Cargo.toml
    cargo clippy --all-targets --release --manifest-path bench/rustls/Cargo.toml -- -D warnings

[doc("Format Justfiles")]
[group("check")]
fmt-just:
    @fd '(^justfile$|\.just$)' -tf -x just --fmt --unstable --justfile {}

[doc("Check Justfile formatting")]
[group("check")]
lint-just:
    @fd '(^justfile$|\.just$)' -tf -x just --check --fmt --unstable --justfile {}

[doc("Auto-fix GitHub Actions workflows")]
[group("check")]
fmt-actions:
    pinact run .github/workflows/*.yml

[doc("Check that workflow actions are pinned; zizmor audits them")]
[group("check")]
lint-actions:
    pinact run --fix=false --no-api .github/workflows/*.yml
    zizmor .github
