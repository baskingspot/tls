import inspect
import json
import os
from pathlib import Path

from scripts import anvil_server
from scripts.anvil_server import copy_new_logs, snapshot_logs, write_run_metadata


def test_write_run_metadata_records_command_and_git(tmp_path: Path):
    write_run_metadata(tmp_path, "java -jar TLS-Anvil.jar server", 4433)

    metadata = json.loads((tmp_path / "run_metadata.json").read_text())
    assert metadata["command"] == "java -jar TLS-Anvil.jar server"
    assert metadata["port"] == 4433
    assert "revision" in metadata["git"]
    assert "dirty" in metadata["git"]


def test_main_writes_run_metadata_before_launching_tls_anvil():
    source = inspect.getsource(anvil_server.main)
    assert source.index("write_run_metadata") < source.index(
        "subprocess.Popen(\n                    cmd"
    )


def test_snapshot_logs_returns_empty_for_missing_or_empty_dir(tmp_path: Path):
    assert snapshot_logs(tmp_path / "missing") == {}

    empty = tmp_path / "empty"
    empty.mkdir()
    assert snapshot_logs(empty) == {}


def test_copy_new_logs_copies_only_new_or_changed_files(tmp_path: Path):
    src = tmp_path / "tool-logs"
    dest = tmp_path / "run" / "logs"
    src.mkdir()

    old = src / "old.log"
    old.write_text("old\n")
    before = snapshot_logs(src)

    new = src / "new.log"
    new.write_text("new\n")
    old.write_text("old changed\n")
    os.utime(old, ns=(before[old.name] + 1_000_000, before[old.name] + 1_000_000))

    copied = copy_new_logs(src, dest, before)

    assert sorted(p.name for p in copied) == ["new.log", "old.log"]
    assert (dest / "new.log").read_text() == "new\n"
    assert (dest / "old.log").read_text() == "old changed\n"


def test_copy_new_logs_ignores_missing_source(tmp_path: Path):
    dest = tmp_path / "run" / "logs"
    assert copy_new_logs(tmp_path / "missing", dest, {}) == []
    assert not dest.exists()


def test_copy_new_logs_ignores_unchanged_files(tmp_path: Path):
    src = tmp_path / "tool-logs"
    dest = tmp_path / "run" / "logs"
    src.mkdir()
    unchanged = src / "unchanged.log"
    unchanged.write_text("same\n")

    before = snapshot_logs(src)
    assert copy_new_logs(src, dest, before) == []
    assert not dest.exists()


def _write_synthetic_chain_provider_state(tmp_path: Path, class_bytes: bytes) -> None:
    """Materialize a synthetic upstream (unpatched) installed-jar state."""
    import zipfile

    lib = tmp_path / "lib"
    lib.mkdir(exist_ok=True)
    jar = lib / "tls-test-framework-1.5.3.jar"
    with zipfile.ZipFile(jar, "w") as archive:
        archive.writestr(
            "de/rub/nds/tlstest/framework/utils/X509CertificateChainProvider.class",
            class_bytes,
        )


def _install_synthetic_paths(monkeypatch, tmp_path: Path) -> None:
    monkeypatch.setattr(
        anvil_server,
        "TLS_TEST_FRAMEWORK_JAR",
        tmp_path / "lib" / "tls-test-framework-1.5.3.jar",
    )


# tls #146 provenance invariant: the tls-test-framework jar is upstream-native
# since v1.5.3, so run metadata binds each run to the exact installed jar and
# the effective X509CertificateChainProvider class bytes — a jar swap or an
# upstream regression in that class is visible in the manifest.
def test_chain_provider_provenance_binds_jar_and_class_hashes(tmp_path, monkeypatch):
    import hashlib

    class_bytes = b"upstream-class-bytes"
    jar_path = tmp_path / "lib" / "tls-test-framework-1.5.3.jar"
    _write_synthetic_chain_provider_state(tmp_path, class_bytes)
    _install_synthetic_paths(monkeypatch, tmp_path)

    provenance = anvil_server.chain_provider_provenance()

    assert provenance["jar_sha256"] == hashlib.sha256(jar_path.read_bytes()).hexdigest()
    assert provenance["chain_provider_class_sha256"] == hashlib.sha256(class_bytes).hexdigest()
    assert provenance["tls_test_framework_jar"] == str(jar_path)

    # Installed jar missing entirely: no digests, no crash.
    jar_path.unlink()
    provenance = anvil_server.chain_provider_provenance()
    assert provenance["jar_sha256"] is None
    assert provenance["chain_provider_class_sha256"] is None


def test_write_run_metadata_records_chain_provider_provenance(tmp_path, monkeypatch):
    _write_synthetic_chain_provider_state(tmp_path, b"upstream-class-bytes")
    _install_synthetic_paths(monkeypatch, tmp_path)
    monkeypatch.chdir(tmp_path)

    anvil_server.write_run_metadata(tmp_path, "java -jar TLS-Anvil.jar server", 4433)

    metadata = json.loads((tmp_path / "run_metadata.json").read_text())
    assert "chain_provider" in metadata
    jar = metadata["chain_provider"]["tls_test_framework_jar"]
    assert isinstance(jar, str)
    assert jar.endswith("tls-test-framework-1.5.3.jar")
    assert metadata["chain_provider"]["jar_sha256"] is not None
    assert metadata["chain_provider"]["chain_provider_class_sha256"] is not None


# CertificateDerivation patch provenance: P-521 client chains are selected only
# when the installed framework jar carries the patched class matching its stamp.
def _write_synthetic_certificate_derivation_state(
    tmp_path: Path, class_bytes: bytes, stamp_lines: list[str] | None
) -> None:
    import zipfile

    lib = tmp_path / "lib"
    lib.mkdir(exist_ok=True)
    jar = lib / "tls-test-framework-1.5.3.jar"
    with zipfile.ZipFile(jar, "w") as archive:
        archive.writestr(
            "de/rub/nds/tlstest/framework/model/derivationParameter/CertificateDerivation.class",
            class_bytes,
        )
    (tmp_path / "CertificateDerivation.java").write_text("// derivation source\n")
    stamp = tmp_path / "framework-provenance"
    if stamp_lines is not None:
        stamp.write_text("\n".join(stamp_lines) + "\n")
    else:
        stamp.unlink(missing_ok=True)


def _install_synthetic_certificate_derivation_paths(monkeypatch, tmp_path: Path) -> None:
    monkeypatch.setattr(
        anvil_server,
        "TLS_TEST_FRAMEWORK_JAR",
        tmp_path / "lib" / "tls-test-framework-1.5.3.jar",
    )
    monkeypatch.setattr(
        anvil_server,
        "CERTIFICATE_DERIVATION_SOURCE",
        tmp_path / "CertificateDerivation.java",
    )
    monkeypatch.setattr(
        anvil_server,
        "CERTIFICATE_DERIVATION_PROVENANCE",
        tmp_path / "framework-provenance",
    )


def _certificate_derivation_stamp(tmp_path: Path, class_bytes: bytes) -> list[str]:
    import hashlib

    jar_path = tmp_path / "lib" / "tls-test-framework-1.5.3.jar"
    return [
        "patched=true",
        f"jar_sha256={hashlib.sha256(jar_path.read_bytes()).hexdigest()}",
        f"class_sha256={hashlib.sha256(class_bytes).hexdigest()}",
        f"source_sha256={hashlib.sha256((tmp_path / 'CertificateDerivation.java').read_bytes()).hexdigest()}",
    ]


def test_certificate_derivation_provenance_detects_patched_unpatched_and_stale(
    tmp_path, monkeypatch
):
    class_bytes = b"derivation-class"
    _write_synthetic_certificate_derivation_state(tmp_path, class_bytes, None)
    _install_synthetic_certificate_derivation_paths(monkeypatch, tmp_path)
    assert anvil_server.certificate_derivation_provenance()["patch_status"] == "unpatched"

    _write_synthetic_certificate_derivation_state(
        tmp_path, class_bytes, _certificate_derivation_stamp(tmp_path, class_bytes)
    )
    provenance = anvil_server.certificate_derivation_provenance()
    assert provenance["patch_status"] == "patched"
    assert provenance["certificate_derivation_class_sha256"] == (
        __import__("hashlib").sha256(class_bytes).hexdigest()
    )

    _write_synthetic_certificate_derivation_state(
        tmp_path, b"tampered-class", _certificate_derivation_stamp(tmp_path, class_bytes)
    )
    assert anvil_server.certificate_derivation_provenance()["patch_status"] == "stale"

    _write_synthetic_certificate_derivation_state(
        tmp_path, class_bytes, _certificate_derivation_stamp(tmp_path, class_bytes)
    )
    (tmp_path / "CertificateDerivation.java").write_text("// edited after build\n")
    assert anvil_server.certificate_derivation_provenance()["patch_status"] == "stale"


# tls #91 validity-patch provenance invariant: run metadata must be able to
# distinguish a jar with the DateTimeAdapter/package-info patch actually
# installed from a pristine upstream jar, a tampered patch, or a patch source
# edited after the jar was built — for BOTH injected classes, not just one.
def _write_synthetic_validity_state(
    tmp_path: Path,
    adapter_bytes: bytes,
    package_info_bytes: bytes,
    provenance_lines: list[str] | None,
) -> None:
    """Materialize a synthetic installed x509-attacker jar + validity stamp."""
    import zipfile

    lib = tmp_path / "lib"
    lib.mkdir(exist_ok=True)
    jar = lib / "x509-attacker-4.3.10.jar"
    with zipfile.ZipFile(jar, "w") as archive:
        archive.writestr("de/rub/nds/x509attacker/config/X509CertificateConfig.class", b"upstream")
        archive.writestr("de/rub/nds/x509attacker/config/DateTimeAdapter.class", adapter_bytes)
        archive.writestr("de/rub/nds/x509attacker/config/package-info.class", package_info_bytes)
    (tmp_path / "DateTimeAdapter.java").write_text("// adapter source\n")
    (tmp_path / "package-info.java").write_text("// package-info source\n")
    stamp = tmp_path / "validity-provenance"
    if provenance_lines is not None:
        stamp.write_text("\n".join(provenance_lines) + "\n")
    else:
        stamp.unlink(missing_ok=True)


def _install_synthetic_validity_paths(monkeypatch, tmp_path: Path) -> None:
    monkeypatch.setattr(
        anvil_server, "X509_ATTACKER_JAR", tmp_path / "lib" / "x509-attacker-4.3.10.jar"
    )
    monkeypatch.setattr(anvil_server, "VALIDITY_ADAPTER_SOURCE", tmp_path / "DateTimeAdapter.java")
    monkeypatch.setattr(
        anvil_server, "VALIDITY_PACKAGE_INFO_SOURCE", tmp_path / "package-info.java"
    )
    monkeypatch.setattr(anvil_server, "VALIDITY_PROVENANCE", tmp_path / "validity-provenance")


def _validity_stamp(tmp_path: Path, adapter_bytes: bytes, package_info_bytes: bytes) -> list[str]:
    import hashlib

    jar_path = tmp_path / "lib" / "x509-attacker-4.3.10.jar"
    return [
        "patched=true",
        f"jar_sha256={hashlib.sha256(jar_path.read_bytes()).hexdigest()}",
        f"adapter_class_sha256={hashlib.sha256(adapter_bytes).hexdigest()}",
        f"package_info_class_sha256={hashlib.sha256(package_info_bytes).hexdigest()}",
        f"adapter_source_sha256={hashlib.sha256((tmp_path / 'DateTimeAdapter.java').read_bytes()).hexdigest()}",
        f"package_info_source_sha256={hashlib.sha256((tmp_path / 'package-info.java').read_bytes()).hexdigest()}",
    ]


def test_validity_adapter_provenance_detects_patched_artifact(tmp_path, monkeypatch):
    import hashlib

    adapter_bytes = b"adapter-class"
    package_info_bytes = b"package-info-class"
    _write_synthetic_validity_state(tmp_path, adapter_bytes, package_info_bytes, None)
    (tmp_path / "validity-provenance").write_text(
        "\n".join(_validity_stamp(tmp_path, adapter_bytes, package_info_bytes)) + "\n"
    )
    _install_synthetic_validity_paths(monkeypatch, tmp_path)

    provenance = anvil_server.validity_adapter_provenance()

    assert provenance["patch_status"] == "patched"
    assert provenance["adapter_class_sha256"] == hashlib.sha256(adapter_bytes).hexdigest()
    assert provenance["package_info_class_sha256"] == hashlib.sha256(package_info_bytes).hexdigest()
    assert provenance["adapter_source_sha256"] == provenance["expected_adapter_source_sha256"]


def test_validity_adapter_provenance_detects_unpatched_tampered_and_stale(tmp_path, monkeypatch):
    adapter_bytes = b"adapter-class"
    package_info_bytes = b"package-info-class"

    # No stamp at all: the installed jar is the pristine upstream artifact.
    _write_synthetic_validity_state(tmp_path, adapter_bytes, package_info_bytes, None)
    _install_synthetic_validity_paths(monkeypatch, tmp_path)
    assert anvil_server.validity_adapter_provenance()["patch_status"] == "unpatched"

    # Live adapter class tampered after the stamp was written: stale.
    _write_synthetic_validity_state(
        tmp_path,
        b"tampered-adapter",
        package_info_bytes,
        _validity_stamp(tmp_path, adapter_bytes, package_info_bytes),
    )
    provenance = anvil_server.validity_adapter_provenance()
    assert provenance["patch_status"] == "stale"
    assert provenance["adapter_class_sha256"] != provenance["expected_adapter_class_sha256"]

    # Stamp missing the package-info digest entirely: the stamp cannot prove
    # the package-level binding is installed, so it is not patched.
    _write_synthetic_validity_state(
        tmp_path,
        adapter_bytes,
        package_info_bytes,
        _validity_stamp(tmp_path, adapter_bytes, package_info_bytes),
    )
    stamp = tmp_path / "validity-provenance"
    stamp.write_text(
        "\n".join(
            line for line in stamp.read_text().splitlines() if not line.startswith("package_info_")
        )
        + "\n"
    )
    provenance = anvil_server.validity_adapter_provenance()
    assert provenance["patch_status"] == "stale"
    assert provenance["expected_package_info_class_sha256"] is None

    # Adapter source edited after the jar was built: source-only drift is stale.
    _write_synthetic_validity_state(
        tmp_path,
        adapter_bytes,
        package_info_bytes,
        _validity_stamp(tmp_path, adapter_bytes, package_info_bytes),
    )
    (tmp_path / "DateTimeAdapter.java").write_text("// edited after build\n")
    provenance = anvil_server.validity_adapter_provenance()
    assert provenance["patch_status"] == "stale"
    assert provenance["adapter_source_sha256"] != provenance["expected_adapter_source_sha256"]

    # Installed jar missing entirely.
    (tmp_path / "lib" / "x509-attacker-4.3.10.jar").unlink()
    provenance = anvil_server.validity_adapter_provenance()
    assert provenance["patch_status"] == "jar_missing"
    assert provenance["jar_sha256"] is None


def test_write_run_metadata_records_validity_adapter_provenance(tmp_path, monkeypatch):
    _write_synthetic_validity_state(tmp_path, b"adapter-class", b"package-info", None)
    _install_synthetic_validity_paths(monkeypatch, tmp_path)
    monkeypatch.chdir(tmp_path)

    anvil_server.write_run_metadata(tmp_path, "java -jar TLS-Anvil.jar server", 4433)

    metadata = json.loads((tmp_path / "run_metadata.json").read_text())
    assert "validity_adapter" in metadata
    assert metadata["validity_adapter"]["patch_status"] == "unpatched"
    assert metadata["validity_adapter"]["x509_attacker_jar"].endswith("x509-attacker-4.3.10.jar")
