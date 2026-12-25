#!/usr/bin/env python3
import argparse
import hashlib
import json
import os
import platform
import shutil
import socket
import subprocess
import sys
import time
import zipfile
from datetime import UTC, datetime
from pathlib import Path

CONF_DIR = Path(__file__).resolve().parents[1]
SERVER_BIN = CONF_DIR / "zig-out" / "bin" / "tlsfuzzer_server"
ANVIL_JAR = CONF_DIR / "zig-out" / "tools" / "TLS-Anvil.jar"
# TLS-Anvil v1.5.3 ships the #91 chain fix upstream. The installed
# tls-test-framework jar is locally patched only for CertificateDerivation's
# P-521 certificate filter (see anvil-chain-provider-patch/NOTICE.md); run
# metadata binds the ACTUAL installed artifact, the provider class bytes, and
# the patched class and source so a jar swap, missing patch, or stale patch is
# visible in the manifest.
TLS_TEST_FRAMEWORK_JAR = ANVIL_JAR.parent / "lib" / "tls-test-framework-1.5.3.jar"
CHAIN_PROVIDER_CLASS = "de/rub/nds/tlstest/framework/utils/X509CertificateChainProvider.class"
CERTIFICATE_DERIVATION_CLASS = (
    "de/rub/nds/tlstest/framework/model/derivationParameter/CertificateDerivation.class"
)
CERTIFICATE_DERIVATION_SOURCE = (
    CONF_DIR / "scripts" / "anvil-chain-provider-patch" / "CertificateDerivation.java"
)
CERTIFICATE_DERIVATION_PROVENANCE = Path(f"{TLS_TEST_FRAMEWORK_JAR}.provenance")
# The conformance build also injects a package-level JAXB DateTime adapter
# (DateTimeAdapter + package-info) into the installed x509-attacker jar
# (#91: upstream marshals the config's DateTime validity fields as empty XML
# elements, so Config.createCopy()/ConfigIO round trips lose the configured
# validity window). Same provenance discipline: hash the ACTUAL installed
# artifact, both injected classes, and both patch sources.
X509_ATTACKER_JAR = ANVIL_JAR.parent / "lib" / "x509-attacker-4.3.10.jar"
VALIDITY_ADAPTER_CLASS = "de/rub/nds/x509attacker/config/DateTimeAdapter.class"
VALIDITY_PACKAGE_INFO_CLASS = "de/rub/nds/x509attacker/config/package-info.class"
VALIDITY_ADAPTER_SOURCE = (
    CONF_DIR / "scripts" / "anvil-chain-provider-patch" / "DateTimeAdapter.java"
)
VALIDITY_PACKAGE_INFO_SOURCE = (
    CONF_DIR / "scripts" / "anvil-chain-provider-patch" / "package-info.java"
)
VALIDITY_PROVENANCE = Path(f"{X509_ATTACKER_JAR}.provenance")
# TLS-Anvil writes testsuite/tlsattacker logs beside the jar under
# `logs/default_<date>_*`. Copy any files changed during a run into that run's
# output directory so timeout/failure evidence stays attached to the capture.
ANVIL_TOOL_LOG_DIR = ANVIL_JAR.parent / "logs"
REPO_ROOT = CONF_DIR.parent


def command_output(args: list[str], cwd: Path) -> str | None:
    try:
        cp = subprocess.run(args, cwd=cwd, capture_output=True, text=True, check=True)
    except OSError, subprocess.CalledProcessError:
        return None
    return cp.stdout.strip()


def git_provenance() -> dict[str, object]:
    revision = command_output(["git", "rev-parse", "--short", "HEAD"], REPO_ROOT)
    status = command_output(["git", "status", "--porcelain"], REPO_ROOT)
    return {"revision": revision or "unknown", "dirty": bool(status)}


def sha256_file(path: Path) -> str | None:
    try:
        with path.open("rb") as handle:
            return hashlib.sha256(handle.read()).hexdigest()
    except OSError:
        return None


def chain_provider_provenance() -> dict[str, str | None]:
    """Live provenance of the installed tls-test-framework jar and provider.

    TLS-Anvil v1.5.3 carries the #91 chain fix natively; the only local
    framework patch is CertificateDerivation for P-521 certificate selection.
    Hashes the installed jar file and the effective provider class bytes read
    from inside it, binding each run to the exact artifact: a jar swap, a
    stale jar, or an upstream regression in the provider class is visible in
    the manifest.
    """
    jar_sha256 = sha256_file(TLS_TEST_FRAMEWORK_JAR)
    class_sha256 = None
    if jar_sha256 is not None:
        with zipfile.ZipFile(TLS_TEST_FRAMEWORK_JAR) as archive:
            class_sha256 = hashlib.sha256(archive.read(CHAIN_PROVIDER_CLASS)).hexdigest()
    return {
        "tls_test_framework_jar": str(TLS_TEST_FRAMEWORK_JAR),
        "jar_sha256": jar_sha256,
        "chain_provider_class_sha256": class_sha256,
    }


def certificate_derivation_provenance() -> dict[str, str | None]:
    """Live provenance of the installed CertificateDerivation patch.

    Mirrors validity_adapter_provenance: hashes the installed framework jar,
    the effective CertificateDerivation.class read from inside it, and the
    in-repo patch source, then compares each digest with the stamp apply.sh
    wrote. ``patched`` only when every digest matches; ``stale`` when a stamp
    exists but a digest differs; ``unpatched`` when there is no stamp.
    """
    jar_sha256 = sha256_file(TLS_TEST_FRAMEWORK_JAR)
    class_sha256 = None
    if jar_sha256 is not None:
        with zipfile.ZipFile(TLS_TEST_FRAMEWORK_JAR) as archive:
            try:
                class_sha256 = hashlib.sha256(
                    archive.read(CERTIFICATE_DERIVATION_CLASS)
                ).hexdigest()
            except KeyError:
                pass
    source_sha256 = sha256_file(CERTIFICATE_DERIVATION_SOURCE)
    expected = _read_stamp(CERTIFICATE_DERIVATION_PROVENANCE)
    if jar_sha256 is None:
        status = "jar_missing"
    elif not expected:
        status = "unpatched"
    elif all(
        digest is not None and digest == expected.get(key)
        for digest, key in (
            (jar_sha256, "jar_sha256"),
            (class_sha256, "class_sha256"),
            (source_sha256, "source_sha256"),
        )
    ):
        status = "patched"
    else:
        status = "stale"
    return {
        "tls_test_framework_jar": str(TLS_TEST_FRAMEWORK_JAR),
        "jar_sha256": jar_sha256,
        "certificate_derivation_class_sha256": class_sha256,
        "certificate_derivation_source_sha256": source_sha256,
        "expected_jar_sha256": expected.get("jar_sha256"),
        "expected_class_sha256": expected.get("class_sha256"),
        "expected_source_sha256": expected.get("source_sha256"),
        "patch_status": status,
    }


def _read_stamp(path: Path) -> dict[str, str]:
    expected: dict[str, str] = {}
    try:
        for line in path.read_text().splitlines():
            key, separator, value = line.partition("=")
            if separator:
                expected[key.strip()] = value.strip()
    except OSError:
        pass
    return expected


def validity_adapter_provenance() -> dict[str, str | None]:
    """Live provenance of the installed (possibly patched) x509-attacker jar.

    Same discipline as chain_provider_provenance: hashes the installed jar,
    the effective bytes of BOTH injected classes (adapter and package-info)
    read from inside it, and both in-repo patch sources, then compares every
    digest against the stamp apply.sh wrote at patch time. ``patched`` only
    when every live digest matches; ``stale`` when a stamp exists but any
    digest is missing or differs (including a patch source edited after the
    build); ``unpatched`` when no stamp exists (pristine upstream jar).
    """
    jar_sha256 = sha256_file(X509_ATTACKER_JAR)
    classes: dict[str, str | None] = {
        "adapter_class_sha256": None,
        "package_info_class_sha256": None,
    }
    if jar_sha256 is not None:
        with zipfile.ZipFile(X509_ATTACKER_JAR) as archive:
            for key, entry in (
                ("adapter_class_sha256", VALIDITY_ADAPTER_CLASS),
                ("package_info_class_sha256", VALIDITY_PACKAGE_INFO_CLASS),
            ):
                try:
                    classes[key] = hashlib.sha256(archive.read(entry)).hexdigest()
                except KeyError:
                    pass
    sources = {
        "adapter_source_sha256": sha256_file(VALIDITY_ADAPTER_SOURCE),
        "package_info_source_sha256": sha256_file(VALIDITY_PACKAGE_INFO_SOURCE),
    }
    expected = _read_stamp(VALIDITY_PROVENANCE)
    if jar_sha256 is None:
        status = "jar_missing"
    elif not expected:
        status = "unpatched"
    elif all(
        digest is not None and digest == expected.get(key)
        for digest, key in (
            (jar_sha256, "jar_sha256"),
            (classes["adapter_class_sha256"], "adapter_class_sha256"),
            (classes["package_info_class_sha256"], "package_info_class_sha256"),
            (sources["adapter_source_sha256"], "adapter_source_sha256"),
            (sources["package_info_source_sha256"], "package_info_source_sha256"),
        )
    ):
        status = "patched"
    else:
        status = "stale"
    return {
        "x509_attacker_jar": str(X509_ATTACKER_JAR),
        "jar_sha256": jar_sha256,
        "adapter_class_sha256": classes["adapter_class_sha256"],
        "package_info_class_sha256": classes["package_info_class_sha256"],
        "adapter_source_sha256": sources["adapter_source_sha256"],
        "package_info_source_sha256": sources["package_info_source_sha256"],
        "expected_jar_sha256": expected.get("jar_sha256"),
        "expected_adapter_class_sha256": expected.get("adapter_class_sha256"),
        "expected_package_info_class_sha256": expected.get("package_info_class_sha256"),
        "expected_adapter_source_sha256": expected.get("adapter_source_sha256"),
        "expected_package_info_source_sha256": expected.get("package_info_source_sha256"),
        "patch_status": status,
    }


def write_run_metadata(output_folder: Path, command: str, port: int) -> None:
    metadata = {
        "generated_at": datetime.now(UTC).isoformat(),
        "host": platform.node(),
        "git": git_provenance(),
        "port": port,
        "server_bin": str(SERVER_BIN),
        "tls_anvil_jar": str(ANVIL_JAR),
        "chain_provider": chain_provider_provenance(),
        "certificate_derivation": certificate_derivation_provenance(),
        "validity_adapter": validity_adapter_provenance(),
        "command": command,
    }
    (output_folder / "run_metadata.json").write_text(json.dumps(metadata, indent=2) + "\n")


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def wait_for_server(proc: subprocess.Popen[bytes], port: int) -> None:
    deadline = time.monotonic() + 5
    captured = bytearray()
    assert proc.stdout is not None
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise RuntimeError(
                f"tls server exited rc={proc.returncode}: {captured.decode(errors='replace')!r}"
            )
        line = proc.stdout.readline()
        if line:
            captured.extend(line)
            if b"tls tlsfuzzer server listening on" in line:
                with socket.create_connection(("127.0.0.1", port), timeout=1):
                    return
        time.sleep(0.05)
    raise RuntimeError(
        f"tls server not ready on 127.0.0.1:{port}; output={captured.decode(errors='replace')!r}"
    )


def terminate(proc: subprocess.Popen[bytes]) -> None:
    if proc.poll() is not None:
        return
    proc.terminate()
    try:
        proc.wait(timeout=2)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait(timeout=2)


def snapshot_logs(log_dir: Path) -> dict[str, int]:
    if not log_dir.is_dir():
        return {}
    return {p.name: p.stat().st_mtime_ns for p in log_dir.iterdir() if p.is_file()}


def copy_new_logs(log_dir: Path, dest_dir: Path, before: dict[str, int]) -> list[Path]:
    if not log_dir.is_dir():
        return []
    copied: list[Path] = []
    for src in sorted(p for p in log_dir.iterdir() if p.is_file()):
        if before.get(src.name) == src.stat().st_mtime_ns:
            continue
        dest_dir.mkdir(parents=True, exist_ok=True)
        dest = dest_dir / src.name
        shutil.copy2(src, dest)
        copied.append(dest)
    return copied


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Run TLS-Anvil server tests against the tls server harness."
    )
    parser.add_argument("--port", type=int, default=0, help="local tls server port; 0 picks one")
    parser.add_argument(
        "--timeout", type=int, default=0, help="seconds before stopping TLS-Anvil; 0 disables"
    )
    parser.add_argument("--strength", default="1", help="TLS-Anvil combinatorial strength")
    parser.add_argument("--parallel-tests", default="1", help="TLS-Anvil parallelTests value")
    parser.add_argument(
        "--parallel-handshakes", default="1", help="TLS-Anvil parallelHandshakes value"
    )
    parser.add_argument("--output-folder", type=Path, default=None)
    args, extra = parser.parse_known_args()

    port = args.port or free_port()
    output_folder = args.output_folder or (
        CONF_DIR / "zig-out" / "anvil" / "server" / datetime.now(UTC).strftime("%Y%m%d-%H%M%S")
    )
    output_folder.mkdir(parents=True, exist_ok=True)
    logs_dir = output_folder / "logs"
    logs_dir.mkdir(parents=True, exist_ok=True)

    env = os.environ.copy()
    env["PORT"] = str(port)
    server = subprocess.Popen(
        [str(SERVER_BIN)],
        cwd=CONF_DIR,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    try:
        wait_for_server(server, port)
        cmd = [
            "java",
            "-jar",
            str(ANVIL_JAR),
            "-disableTcpDump",
            "-strength",
            args.strength,
            "-parallelTests",
            args.parallel_tests,
            "-parallelHandshakes",
            args.parallel_handshakes,
            "-outputFolder",
            str(output_folder),
            *extra,
            "server",
            "-connect",
            f"127.0.0.1:{port}",
        ]
        command = " ".join(cmd)
        print(command, flush=True)
        (logs_dir / "TLS-Anvil.command.txt").write_text(command + "\n")
        write_run_metadata(output_folder, command, port)
        tool_logs_before = snapshot_logs(ANVIL_TOOL_LOG_DIR)
        timeout = args.timeout or None
        stdout_path = logs_dir / "TLS-Anvil.stdout.log"
        try:
            with stdout_path.open("wb") as stdout:
                anvil = subprocess.Popen(
                    cmd,
                    cwd=CONF_DIR,
                    stdout=stdout,
                    stderr=subprocess.STDOUT,
                )
                try:
                    return anvil.wait(timeout=timeout)
                except subprocess.TimeoutExpired:
                    terminate(anvil)
                    print(
                        f"TLS-Anvil timed out after {args.timeout}s; partial results: {output_folder}",
                        file=sys.stderr,
                    )
                    return 124
        finally:
            copied = copy_new_logs(ANVIL_TOOL_LOG_DIR, logs_dir, tool_logs_before)
            if copied:
                print(
                    "copied TLS-Anvil logs: " + ", ".join(str(p) for p in copied),
                    file=sys.stderr,
                )
    finally:
        terminate(server)


if __name__ == "__main__":
    raise SystemExit(main())
