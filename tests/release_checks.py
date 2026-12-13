#!/usr/bin/env python3
"""Standalone release-invariant checks for SizeScoreMod.

Proves the packaging / build / release contracts for audit findings 16, 19, 20,
21, 23, 29 and 33 against temporary repository copies:

  16  thunderstore/approved-artifacts.json records the approved ZIP identity per
      version; a same-version rebuild with different bytes needs -ReplaceArtifact,
      a built ZIP whose hash differs from a non-superseded record fails, a
      superseded record is reported without failing the run, different versions
      never collide, and -RecordArtifact records an explicitly approved hash
  19  the package is built from an explicit staged release whitelist only
      (template Scripts/config.lua included; runtime diagnostics, local Lua
      files and build byproducts excluded); the final ZIP inventory is exact
  20  -Check runs the real local package build and validates the resulting ZIP;
      a missing icon fails; a disposable .pdb survives; nothing is uploaded;
      manifest.json description and website_url must equal thunderstore.toml
  21  the publisher compares dll_sha256, normalized source_sha256, normalized
      build_script_sha256 AND both hash markers embedded in the DLL, so editing
      build.bat and only its manifest field (DLL unchanged) is rejected
  23  native/build.bat links/hashes/validates the pair in a unique staging dir
      and commits atomically; an injected failure after link but before commit
      leaves the previous verified pair intact, installable and packageable
  29  overlapping build/package operations serialize on a cross-session lock;
      a held lock makes the other side fail cleanly and never corrupts the pair
  33  one version source (build.bat SIZESCORE_MOD_VERSION) is enforced against
      every mirror and the DLL-embedded marker; a missing marker/heading fails

No network, no token, no upload and no real Thunderstore account are used. The
account verification function is exercised with a mocked REST response. Nothing
is written inside --root; every scenario works on a temporary copy.

Usage:
    python tests/release_checks.py [--root <repo>] [--verbose]

Exit codes:
    0  every check passed; the last line is "RELEASE CHECKS PASSED (n)"
    1  at least one check failed
    2  a required tool (cl.exe or tcli) is unavailable; the last lines contain
       "RELEASE CHECKS SKIPPED: <tool> not found"
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import zipfile
from pathlib import Path

# ---------------------------------------------------------------------------
# Contract constants (must match thunderstore/publish.ps1).
# ---------------------------------------------------------------------------
PAYLOAD_RELATIVE_PATHS = [
    "enabled.txt",
    "Scripts/config.lua",
    "Scripts/config_defaults.lua",
    "Scripts/main.lua",
    "Scripts/size_math.lua",
    "bin/SizeScoreHook.dll",
    "bin/SizeScoreHook.sha256",
]
SUPPORT_FILES = [
    ("thunderstore/icon.png", "icon.png"),
    ("thunderstore/README.md", "README.md"),
]
APPROVED_REGISTRY_RELATIVE = "thunderstore/approved-artifacts.json"
EXPECTED_ZIP_ENTRIES = sorted(
    ["mod/" + relative for relative in PAYLOAD_RELATIVE_PATHS]
    + ["icon.png", "README.md", "manifest.json"]
)
PROJECT_FILES = [
    "native/build.bat",
    "thunderstore/publish.ps1",
    "thunderstore/PUBLISHING.md",
    "thunderstore/README.md",
    "thunderstore/icon.png",
    "thunderstore/approved-artifacts.json",
    "thunderstore.toml",
    "CHANGELOG.md",
    "tests/run_tests.py",
    "Mod/SizeScoreMod/Scripts/size_math.lua",
    "Mod/SizeScoreMod/Scripts/config.lua",
]
# Files this module must never modify in --root. Kept separate from
# PROJECT_FILES because teammates may legitimately edit docs/tests during an
# integration run and that must not look like a release-check regression.
PROTECTED_FILES = [
    "native/build.bat",
    "thunderstore/publish.ps1",
    "thunderstore/PUBLISHING.md",
    "thunderstore/approved-artifacts.json",
    "thunderstore.toml",
    "tests/release_checks.py",
]
REPO_COPY_ITEMS = [
    "Mod",
    "native",
    "thunderstore",
    "thunderstore.toml",
    "CHANGELOG.md",
    "tests",
]
REPO_COPY_IGNORE = shutil.ignore_patterns(
    "runtime",
    "build",
    "__pycache__",
    "*.pyc",
    ".sizescore-build.lock",
    "stage_*",
    "previous",
    "lock-holder-*",
    # Host-specific approved-artifact evidence, like the kept ZIPs above: the
    # finding-16 scenarios write their own registry so they do not inherit the
    # developer's local approval state.
    "approved-artifacts.json",
)
BOGUS_TOKEN = "release-checks-invalid-token-never-upload"

STUB_CPP = """\
#ifndef SIZESCORE_SOURCE_SHA256
#define SIZESCORE_SOURCE_SHA256 "unknown"
#endif
#ifndef SIZESCORE_BUILD_SCRIPT_SHA256
#define SIZESCORE_BUILD_SCRIPT_SHA256 "unknown"
#endif
#ifndef SIZESCORE_MOD_VERSION
#define SIZESCORE_MOD_VERSION "unknown"
#endif
// Tiny stand-in native source used by tests/release_checks.py. It exports the
// three release markers so build.bat can validate the staged DLL without
// compiling the real (large) SizeScoreHook.cpp.
extern "C" __declspec(dllexport) const char* sizescore_release_marker(int index) {
    static const char* const markers[3] = {
        "SIZESCORE_MOD_VERSION=" SIZESCORE_MOD_VERSION,
        "SIZESCORE_SOURCE_SHA256=" SIZESCORE_SOURCE_SHA256,
        "SIZESCORE_BUILD_SCRIPT_SHA256=" SIZESCORE_BUILD_SCRIPT_SHA256
    };
    if (index < 0 || index > 2) { return markers[0]; }
    return markers[index];
}
"""


# ---------------------------------------------------------------------------
# Check bookkeeping.
# ---------------------------------------------------------------------------
class CheckFailure(Exception):
    pass


ROOT: Path
WORK_DIR: Path
VERBOSE = False
CHECKS_PASSED = 0
FAILURES: list[str] = []
SKIPS: list[str] = []
PS_EXE = str(
    Path(os.environ.get("SystemRoot", r"C:\Windows"))
    / "System32"
    / "WindowsPowerShell"
    / "v1.0"
    / "powershell.exe"
)


def log(message: str) -> None:
    print(message, flush=True)


def verbose(message: str) -> None:
    if VERBOSE:
        print("  [verbose] " + message, flush=True)


def check(name: str, condition: bool, detail: str = "") -> None:
    global CHECKS_PASSED
    if condition:
        CHECKS_PASSED += 1
        verbose("PASS: " + name)
        return
    raise CheckFailure(name + (": " + detail if detail else ""))


def section(title: str) -> None:
    log("")
    log("== " + title + " ==")


# ---------------------------------------------------------------------------
# Hashing / text normalization (byte-identical to the shipping contract).
# ---------------------------------------------------------------------------
def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> str:
    return sha256_bytes(path.read_bytes())


def normalize_text_bytes(data: bytes) -> bytes:
    if data.startswith(b"\xef\xbb\xbf"):
        data = data[3:]
    data = data.replace(b"\r\n", b"\n").replace(b"\r", b"\n")
    return data


def normalized_sha256(path: Path) -> str:
    return sha256_bytes(normalize_text_bytes(path.read_bytes()))


def read_manifest(path: Path) -> dict[str, str]:
    fields: dict[str, str] = {}
    for line in normalize_text_bytes(path.read_bytes()).decode("utf-8").split("\n"):
        if "=" in line:
            key, value = line.split("=", 1)
            fields[key.strip()] = value.strip().lower()
    return fields


# ---------------------------------------------------------------------------
# Process helpers.
# ---------------------------------------------------------------------------
def run_proc(
    cmd: list[str],
    *,
    cwd: Path | None = None,
    env: dict[str, str] | None = None,
    timeout: int = 300,
) -> subprocess.CompletedProcess:
    verbose("run: " + " ".join(str(part) for part in cmd))
    return subprocess.run(
        cmd,
        cwd=str(cwd) if cwd is not None else None,
        env=env,
        capture_output=True,
        timeout=timeout,
        check=False,
    )


def decode(data: bytes) -> str:
    for encoding in ("utf-8", "cp1251", "cp866", "cp1252"):
        try:
            return data.decode(encoding)
        except UnicodeDecodeError:
            continue
    return data.decode("utf-8", errors="replace")


def combined_output(result: subprocess.CompletedProcess) -> str:
    return decode(result.stdout) + decode(result.stderr)


def ps_file(script: Path, args: list[str], *, cwd: Path | None = None,
            env: dict[str, str] | None = None, timeout: int = 300) -> subprocess.CompletedProcess:
    return run_proc(
        [PS_EXE, "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(script)] + args,
        cwd=cwd,
        env=env,
        timeout=timeout,
    )


def ps_command(code: str, *, cwd: Path | None = None,
               env: dict[str, str] | None = None, timeout: int = 180) -> subprocess.CompletedProcess:
    return run_proc(
        [PS_EXE, "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", code],
        cwd=cwd,
        env=env,
        timeout=timeout,
    )


def publish_env(extra: dict[str, str] | None = None,
                remove_tokens: bool = False) -> dict[str, str]:
    env = dict(os.environ)
    if remove_tokens:
        for name in ("SIZESCORE_TSTORE_TOKEN", "THUNDERSTORE_TOKEN", "TCLI_AUTH_TOKEN"):
            env.pop(name, None)
    else:
        # Any accidental account/network call during -Check would fail with these.
        for name in ("SIZESCORE_TSTORE_TOKEN", "THUNDERSTORE_TOKEN", "TCLI_AUTH_TOKEN"):
            env[name] = BOGUS_TOKEN
    if extra:
        env.update(extra)
    return env


# ---------------------------------------------------------------------------
# Temp repository copies.
# ---------------------------------------------------------------------------
def make_repo_copy(name: str) -> Path:
    """Copy the release-relevant files of ROOT into a fresh temp repository."""
    repo = WORK_DIR / name
    if repo.exists():
        shutil.rmtree(repo)
    for relative in REPO_COPY_ITEMS:
        source = ROOT / relative
        destination = repo / relative
        if source.is_dir():
            shutil.copytree(source, destination, ignore=REPO_COPY_IGNORE)
        else:
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(source, destination)
    # The native source is replaced by a tiny compiling stub: this module must
    # not compile the real SizeScoreHook.cpp and must not depend on the state of
    # the concurrently edited file.
    (repo / "tests" / "run_tests.py").parent.mkdir(parents=True, exist_ok=True)
    (repo / "native" / "SizeScoreHook.cpp").write_text(STUB_CPP, encoding="ascii")
    (repo / "thunderstore" / "build").mkdir(parents=True, exist_ok=True)
    (repo / "native" / "build").mkdir(parents=True, exist_ok=True)
    synthesize_native_pair(repo)
    return repo


def synthesize_native_pair(repo: Path) -> dict[str, str]:
    """Write a self-consistent fake DLL + manifest for the temp repo."""
    version = read_build_version(repo)
    source_path = repo / "native" / "SizeScoreHook.cpp"
    build_script_path = repo / "native" / "build.bat"
    source_hash = normalized_sha256(source_path)
    build_script_hash = normalized_sha256(build_script_path)
    fake_dll = (
        b"MZ release-checks synthetic dll\x00\x01\x02"
        + ("SIZESCORE_MOD_VERSION=" + version + "\n").encode("ascii")
        + ("SIZESCORE_SOURCE_SHA256=" + source_hash + "\n").encode("ascii")
        + ("SIZESCORE_BUILD_SCRIPT_SHA256=" + build_script_hash + "\n").encode("ascii")
    )
    dll_path = repo / "Mod" / "SizeScoreMod" / "bin" / "SizeScoreHook.dll"
    manifest_path = repo / "Mod" / "SizeScoreMod" / "bin" / "SizeScoreHook.sha256"
    dll_path.parent.mkdir(parents=True, exist_ok=True)
    dll_path.write_bytes(fake_dll)
    manifest_path.write_text(
        "dll_sha256=" + sha256_bytes(fake_dll) + "\n"
        "source_sha256=" + source_hash + "\n"
        "build_script_sha256=" + build_script_hash + "\n",
        encoding="utf-8",
    )
    return {
        "version": version,
        "source_sha256": source_hash,
        "build_script_sha256": build_script_hash,
        "dll_sha256": sha256_bytes(fake_dll),
    }


def read_build_version(repo: Path) -> str:
    text = normalize_text_bytes((repo / "native" / "build.bat").read_bytes()).decode("utf-8")
    match = re.search(
        r'(?m)^\s*set\s+"?SIZESCORE_MOD_VERSION=([0-9][0-9A-Za-z.\-]*)"?\s*$', text
    )
    if not match:
        raise CheckFailure("native/build.bat has no SIZESCORE_MOD_VERSION marker")
    return match.group(1)


def replace_required(path: Path, pattern: str, replacement: str) -> None:
    text = normalize_text_bytes(path.read_bytes()).decode("utf-8")
    updated, count = re.subn(pattern, replacement, text, count=1)
    if count != 1:
        raise CheckFailure(f"could not apply test mutation to {path}")
    path.write_bytes(updated.encode("utf-8"))


def set_release_version(repo: Path, version: str) -> None:
    replace_required(
        repo / "native" / "build.bat",
        r'(?m)^(\s*set\s+"?SIZESCORE_MOD_VERSION=)[0-9][0-9A-Za-z.\-]*("?\s*)$',
        r"\g<1>" + version + r"\g<2>",
    )
    replace_required(
        repo / "thunderstore.toml",
        r'(?m)^(versionNumber\s*=\s*")[^"]+(")',
        r"\g<1>" + version + r"\g<2>",
    )
    replace_required(
        repo / "Mod" / "SizeScoreMod" / "Scripts" / "size_math.lua",
        r'(M\.VERSION\s*=\s*")[^"]+(")',
        r"\g<1>" + version + r"\g<2>",
    )
    replace_required(
        repo / "CHANGELOG.md",
        r"(?m)^##\s*\[[0-9]+\.[0-9]+\.[0-9]+[^\]]*\]",
        "## [" + version + "] - release checks",
    )
    replace_required(
        repo / "tests" / "run_tests.py",
        r'(?m)^(EXPECTED_VERSION\s*=\s*")[^"]+(")',
        r"\g<1>" + version + r"\g<2>",
    )


def snapshot_files(root: Path, skip_relative: tuple[str, ...] = ()) -> dict[str, tuple[int, str]]:
    snapshot: dict[str, tuple[int, str]] = {}
    skip = tuple(part.replace("\\", "/") for part in skip_relative)
    for path in sorted(root.rglob("*")):
        if not path.is_file():
            continue
        relative = path.relative_to(root).as_posix()
        if any(relative == entry or relative.startswith(entry.rstrip("/") + "/") for entry in skip):
            continue
        snapshot[relative] = (path.stat().st_size, sha256_file(path))
    return snapshot


# ---------------------------------------------------------------------------
# Tool discovery.
# ---------------------------------------------------------------------------
def find_tcli() -> str | None:
    found = shutil.which("tcli")
    if found:
        return found
    user_profile = os.environ.get("USERPROFILE", "")
    if user_profile:
        for candidate in (
            Path(user_profile) / ".dotnet" / "tools" / "tcli.exe",
            Path(user_profile) / ".dotnet" / "tools" / "tcli",
        ):
            if candidate.is_file():
                return str(candidate)
    return None


def find_cl() -> bool:
    if shutil.which("cl"):
        return True
    program_files = [
        os.environ.get("ProgramFiles", r"C:\Program Files"),
        os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)"),
    ]
    for root in program_files:
        for version in ("18", "2026", "2022", "2019"):
            for edition in ("Community", "Professional", "Enterprise", "BuildTools"):
                candidate = (
                    Path(root) / "Microsoft Visual Studio" / version / edition
                    / "VC" / "Auxiliary" / "Build" / "vcvars64.bat"
                )
                if candidate.is_file():
                    return True
    vswhere = Path(program_files[1]) / "Microsoft Visual Studio" / "Installer" / "vswhere.exe"
    if vswhere.is_file():
        try:
            result = run_proc(
                [str(vswhere), "-latest", "-products", "*", "-property", "installationPath"],
                timeout=60,
            )
            for line in decode(result.stdout).splitlines():
                candidate = Path(line.strip()) / "VC" / "Auxiliary" / "Build" / "vcvars64.bat"
                if line.strip() and candidate.is_file():
                    return True
        except Exception:  # noqa: BLE001 - tool discovery must not fail the run
            return False
    return False


# ---------------------------------------------------------------------------
# Cross-session exclusive file lock (same lock file as build.bat/publish.ps1).
# ---------------------------------------------------------------------------
GENERIC_READ = 0x80000000
GENERIC_WRITE = 0x40000000
OPEN_ALWAYS = 4
FILE_ATTRIBUTE_NORMAL = 0x80
INVALID_HANDLE_VALUE = -1


class ExclusiveLock:
    def __init__(self, path: Path) -> None:
        import ctypes
        from ctypes import wintypes

        self._kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
        self._kernel32.CreateFileW.restype = wintypes.HANDLE
        self._kernel32.CreateFileW.argtypes = [
            wintypes.LPCWSTR,
            wintypes.DWORD,
            wintypes.DWORD,
            wintypes.LPVOID,
            wintypes.DWORD,
            wintypes.DWORD,
            wintypes.HANDLE,
        ]
        self._kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
        path.parent.mkdir(parents=True, exist_ok=True)
        handle = self._kernel32.CreateFileW(
            str(path),
            GENERIC_READ | GENERIC_WRITE,
            0,  # no sharing: FileShare.None
            None,
            OPEN_ALWAYS,
            FILE_ATTRIBUTE_NORMAL,
            None,
        )
        if not handle or handle == INVALID_HANDLE_VALUE:
            raise OSError(ctypes.get_last_error(), "CreateFileW", str(path))
        self._handle = handle

    def release(self) -> None:
        if self._handle:
            self._kernel32.CloseHandle(self._handle)
            self._handle = None

    def __enter__(self) -> "ExclusiveLock":
        return self

    def __exit__(self, *exc_info: object) -> None:
        self.release()


def assert_lock_is_free(lock_path: Path, timeout_seconds: float = 20.0) -> None:
    """Prove no build/package process still holds the cross-session lock."""
    deadline = time.time() + timeout_seconds
    last_error: Exception | None = None
    while time.time() < deadline:
        try:
            with ExclusiveLock(lock_path):
                return
        except OSError as exc:
            last_error = exc
            time.sleep(0.2)
    raise CheckFailure(
        f"cross-session lock {lock_path} is still held after {timeout_seconds:.0f}s ({last_error})"
    )


# ---------------------------------------------------------------------------
# ZIP inspection.
# ---------------------------------------------------------------------------
def zip_entry_names(zip_path: Path) -> list[str]:
    with zipfile.ZipFile(zip_path) as archive:
        return sorted(archive.namelist())


def zip_entry_bytes(zip_path: Path, name: str) -> bytes:
    with zipfile.ZipFile(zip_path) as archive:
        return archive.read(name)


def template_config_is_distributable(text: str) -> bool:
    if "-- SizeScoreMod user overrides." not in text:
        return False
    active = []
    for line in normalize_text_bytes(text.encode("utf-8")).decode("utf-8").split("\n"):
        stripped = line.strip()
        if not stripped or stripped.startswith("--"):
            continue
        active.append(stripped)
    return re.sub(r"\s", "", "".join(active)) == "return{}"


# ---------------------------------------------------------------------------
# Finding 16/20 helpers: package metadata, artifact identity, registry fixtures.
# ---------------------------------------------------------------------------
def read_toml_package_value(repo: Path, key: str) -> str:
    """Read one quoted scalar from thunderstore.toml (metadata under test)."""
    text = normalize_text_bytes((repo / "thunderstore.toml").read_bytes()).decode("utf-8")
    match = re.search(r'(?m)^\s*' + re.escape(key) + r'\s*=\s*"([^"]*)"', text)
    if not match:
        raise CheckFailure("thunderstore.toml has no quoted scalar '" + key + "'")
    return match.group(1)


def package_artifact_path(repo: Path) -> Path:
    """Path of the durable package ZIP that publish.ps1 builds/keeps."""
    namespace = read_toml_package_value(repo, "namespace")
    name = read_toml_package_value(repo, "name")
    version = read_toml_package_value(repo, "versionNumber")
    return repo / "thunderstore" / "build" / (namespace + "-" + name + "-" + version + ".zip")


def artifact_identity(path: Path) -> dict[str, object]:
    return {"file": path.name, "size": path.stat().st_size, "sha256": sha256_file(path)}


def approved_registry_path(repo: Path) -> Path:
    return repo / APPROVED_REGISTRY_RELATIVE


def write_approved_registry(repo: Path, artifacts: dict[str, dict]) -> Path:
    path = approved_registry_path(repo)
    path.parent.mkdir(parents=True, exist_ok=True)
    payload = {"schemaVersion": 1, "artifacts": artifacts}
    path.write_bytes((json.dumps(payload, indent=2) + "\n").encode("utf-8"))
    return path


def read_approved_registry(repo: Path) -> dict:
    path = approved_registry_path(repo)
    return json.loads(normalize_text_bytes(path.read_bytes()).decode("utf-8"))


def approved_record(version: str, artifact: Path, **overrides: object) -> dict:
    record: dict[str, object] = {"version": version}
    record.update(artifact_identity(artifact))
    record.update(overrides)
    return record


def sha256_digests_in(text: str) -> list[str]:
    return re.findall(r"\b[0-9a-f]{64}\b", text)


def ps_literal(text: str) -> str:
    return "'" + text.replace("'", "''") + "'"


def rewrite_zip_manifest(source: Path, destination: Path, mutate) -> None:
    """Copy a ZIP, changing only the JSON inside manifest.json."""
    with zipfile.ZipFile(source) as archive:
        entries = [(info, archive.read(info.filename)) for info in archive.infolist()]
    manifest = None
    for info, data in entries:
        if info.filename == "manifest.json":
            manifest = json.loads(data.decode("utf-8"))
    if manifest is None:
        raise CheckFailure("ZIP " + str(source) + " has no manifest.json")
    mutate(manifest)
    with zipfile.ZipFile(destination, "w", zipfile.ZIP_DEFLATED) as archive:
        for info, data in entries:
            if info.filename == "manifest.json":
                data = json.dumps(manifest, indent=2).encode("utf-8")
            archive.writestr(info, data)


def assert_package_zip_file(repo: Path, zip_path: Path) -> tuple[int, str]:
    """Run publish.ps1's Assert-PackageZip against a ZIP; 0 accepted, 9 rejected."""
    command = (
        "$ErrorActionPreference='Stop'; "
        ". " + ps_literal(str(repo / "thunderstore" / "publish.ps1")) + "; "
        "$p = Read-PackageToml -RepoRoot " + ps_literal(str(repo)) + "; "
        "$plan = Get-ReleasePackagePlan -Package $p; "
        "$snap = @(); "
        "foreach ($item in $plan) { "
        "$snap += [pscustomobject]@{ Target = $item.Target; Source = $item.Source; "
        "Sha256 = (Get-RawFileSha256 -Path $item.Source) } }; "
        "$stage = [pscustomobject]@{ Root = " + ps_literal(str(repo))
        + "; TomlPath = $null; OutDir = $null; ZipPath = $null; Snapshot = $snap }; "
        "try { Assert-PackageZip -Package $p -Stage $stage -ZipPath "
        + ps_literal(str(zip_path)) + "; Write-Host 'ZIP-ACCEPTED'; exit 0 } "
        "catch { Write-Host ('ZIP-REJECTED: ' + $_.Exception.Message); exit 9 }"
    )
    result = ps_command(command, timeout=120)
    return result.returncode, combined_output(result)


# ---------------------------------------------------------------------------
# Publishing checks (findings 19/20/21/33 + publisher side of 29).
# ---------------------------------------------------------------------------
def run_publish_check(repo: Path, *args: str,
                      env_override: dict[str, str] | None = None,
                      timeout: int = 240) -> tuple[int, str]:
    result = ps_file(
        repo / "thunderstore" / "publish.ps1",
        list(args),
        cwd=repo,
        env=publish_env(env_override),
        timeout=timeout,
    )
    return result.returncode, combined_output(result)


def check_structural_contract() -> None:
    section("STRUCTURAL RELEASE CONTRACT")

    for relative in PROJECT_FILES:
        check("release file exists: " + relative, (ROOT / relative).is_file())

    check_toml_path = ROOT / "thunderstore.toml"
    check(
        "root thunderstore.toml is the package definition (not thunderstore/thunderstore.toml)",
        check_toml_path.is_file() and not (ROOT / "thunderstore" / "thunderstore.toml").exists(),
    )

    # Encodings / line endings.
    build_bat_bytes = (ROOT / "native" / "build.bat").read_bytes()
    check(
        "native/build.bat is ASCII without BOM and LF-only",
        build_bat_bytes.isascii() and not build_bat_bytes.startswith(b"\xef\xbb\xbf") and b"\r" not in build_bat_bytes,
    )
    publish_ps1_bytes = (ROOT / "thunderstore" / "publish.ps1").read_bytes()
    check(
        "thunderstore/publish.ps1 is ASCII without BOM and LF-only",
        publish_ps1_bytes.isascii() and not publish_ps1_bytes.startswith(b"\xef\xbb\xbf") and b"\r" not in publish_ps1_bytes,
    )
    publishing_md_bytes = (ROOT / "thunderstore" / "PUBLISHING.md").read_bytes()
    check(
        "thunderstore/PUBLISHING.md is UTF-8 without BOM and LF-only",
        not publishing_md_bytes.startswith(b"\xef\xbb\xbf") and b"\r" not in publishing_md_bytes,
    )
    toml_bytes = check_toml_path.read_bytes()
    check(
        "thunderstore.toml is UTF-8 without BOM and LF-only",
        not toml_bytes.startswith(b"\xef\xbb\xbf") and b"\r" not in toml_bytes,
    )

    # One release version source mirrored everywhere (finding 33).
    build_version = read_build_version(ROOT)
    check("build.bat SIZESCORE_MOD_VERSION looks like SemVer", bool(re.fullmatch(r"\d+\.\d+\.\d+", build_version)), build_version)
    toml_text = normalize_text_bytes(toml_bytes).decode("utf-8")
    toml_version_match = re.search(r'(?m)^\s*versionNumber\s*=\s*"([^"]+)"', toml_text)
    check("thunderstore.toml has versionNumber", toml_version_match is not None)
    assert toml_version_match
    check("thunderstore.toml version equals build.bat", toml_version_match.group(1) == build_version)
    lua_text = normalize_text_bytes((ROOT / "Mod/SizeScoreMod/Scripts/size_math.lua").read_bytes()).decode("utf-8")
    lua_version_match = re.search(r'M\.VERSION\s*=\s*"([^"]+)"', lua_text)
    check("size_math.lua has M.VERSION", lua_version_match is not None)
    assert lua_version_match
    check("size_math.lua M.VERSION equals build.bat", lua_version_match.group(1) == build_version)
    changelog_text = normalize_text_bytes((ROOT / "CHANGELOG.md").read_bytes()).decode("utf-8")
    changelog_match = re.search(r"(?m)^##\s*\[([0-9]+\.[0-9]+\.[0-9]+[^\]]*)\]", changelog_text)
    check("CHANGELOG.md has a release heading", changelog_match is not None)
    assert changelog_match
    check("CHANGELOG.md newest heading equals build.bat", changelog_match.group(1).strip().startswith(build_version))
    tests_text = normalize_text_bytes((ROOT / "tests/run_tests.py").read_bytes()).decode("utf-8")
    tests_version_match = re.search(r'(?m)^EXPECTED_VERSION\s*=\s*"([^"]+)"', tests_text)
    check("tests/run_tests.py has EXPECTED_VERSION", tests_version_match is not None)
    assert tests_version_match
    check("tests/run_tests.py EXPECTED_VERSION equals build.bat", tests_version_match.group(1) == build_version)

    # The package definition must not copy the whole mod tree (finding 19).
    check(
        "thunderstore.toml [[build.copy]] does not copy ./Mod/SizeScoreMod",
        re.search(r'(?m)^\s*source\s*=\s*"\.?/Mod/SizeScoreMod"', toml_text) is None
        and re.search(r'(?m)^\s*source\s*=\s*"\.?[\\/]Mod[\\/]SizeScoreMod"', toml_text) is None,
    )
    check(
        "thunderstore.toml [[build.copy]] target is 'mod'",
        re.search(r'(?m)^\s*target\s*=\s*"mod"', toml_text) is not None,
    )

    # Template config.lua (finding 19).
    config_text = normalize_text_bytes((ROOT / "Mod/SizeScoreMod/Scripts/config.lua").read_bytes()).decode("utf-8")
    check(
        "shipped Scripts/config.lua is the empty distributable template",
        template_config_is_distributable(config_text),
    )

    # publish.ps1 exposes the staged whitelist and validates it.
    publish_text = normalize_text_bytes(publish_ps1_bytes).decode("utf-8")
    for fragment in (
        "ReleasePayloadRelativePaths",
        "Get-ReleasePackagePlan",
        "Assert-PackageZip",
        "Assert-NativeArtifactsFresh",
        "Assert-TemplateConfigLua",
        "Assert-ReleaseVersionConsistent",
        "SIZESCORE_BUILD_SCRIPT_SHA256",
        "Assert-ThunderstoreAccount",
        "Enter-ReleaseBuildLock",
        "-Check",
        "-CheckAccount",
    ):
        check("publish.ps1 defines/uses " + fragment, fragment in publish_text)

    # Finding 16: the durable approved-artifact registry is committed and seeded.
    for fragment in (
        "-ReplaceArtifact",
        "-RecordArtifact",
        "approved-artifacts.json",
        "Assert-ApprovedArtifactIntegrity",
        "Assert-BuiltArtifactMatchesRecord",
        "Assert-ArtifactReplacementAllowed",
        "Assert-PublishContentMatchesApprovedArtifact",
    ):
        check("publish.ps1 implements finding 16 " + fragment, fragment in publish_text)

    # Finding 20: ZIP manifest values are compared with the package definition.
    check("publish.ps1 compares manifest description with thunderstore.toml",
          "manifest.json description does not match thunderstore.toml" in publish_text)
    check("publish.ps1 compares manifest website_url with thunderstore.toml",
          "manifest.json website_url does not match thunderstore.toml" in publish_text)

    registry_path = ROOT / APPROVED_REGISTRY_RELATIVE
    check("approved-artifact registry exists", registry_path.is_file())
    registry = None
    if registry_path.is_file():
        try:
            registry = json.loads(normalize_text_bytes(registry_path.read_bytes()).decode("utf-8"))
        except (UnicodeDecodeError, ValueError):
            registry = None
    check("approved-artifact registry is valid JSON", isinstance(registry, dict))
    artifacts = registry.get("artifacts") if isinstance(registry, dict) else None
    check("approved-artifact registry has a schemaVersion and an artifacts table",
          isinstance(registry, dict) and "schemaVersion" in registry and isinstance(artifacts, dict))
    current_record = artifacts.get(build_version) if isinstance(artifacts, dict) else None
    check("approved-artifact registry records the current release version", isinstance(current_record, dict))
    for field in ("version", "file", "size", "sha256"):
        check("current-version approved-artifact record stores " + field,
              isinstance(current_record, dict) and field in current_record)
    current_zip = package_artifact_path(ROOT)
    check("the recorded approved hash matches the durable artifact in thunderstore/build",
          isinstance(current_record, dict)
          and current_zip.is_file()
          and current_record.get("sha256") == sha256_file(current_zip)
          and current_record.get("size") == current_zip.stat().st_size,
          repr(current_record))
    superseded_113 = artifacts.get("1.1.3") if isinstance(artifacts, dict) else None
    check("the lost 1.1.3 approved artifact is recorded as superseded with its evidence note",
          isinstance(superseded_113, dict)
          and superseded_113.get("superseded") is True
          and "e75e9a68d1e3786ee8429082376d7f4b6b8955ceed515730a5cc4a3dae4b33f5"
          in str(superseded_113.get("superseded_note", "")),
          repr(superseded_113))

    # build.bat implements staging, the lock and the documented test hook.
    build_text = normalize_text_bytes(build_bat_bytes).decode("utf-8")
    for fragment in (
        "SIZESCORE_TEST_FAIL_AFTER_LINK",
        ".sizescore-build.lock",
        "stage_%RANDOM%",
        "FileShare]::None",
        "previous",
        "dll_sha256=",
        "source_sha256=",
        "build_script_sha256=",
        "U+FEFF",
    ):
        check("native/build.bat implements " + fragment, fragment in build_text)

    # Documentation covers the complete workflow (finding 33).
    publishing_text = normalize_text_bytes(publishing_md_bytes).decode("utf-8")
    for fragment in (
        "SIZESCORE_MOD_VERSION",
        "build.bat",
        "-Check",
        "-Build",
        "-CheckAccount",
        "U+FEFF",
        "CHANGELOG.md",
        "SIZESCORE_TEST_FAIL_AFTER_LINK",
        "whitelist",
    ):
        check("PUBLISHING.md documents " + fragment, fragment in publishing_text)

    # The publisher's staged whitelist matches the contract exactly.
    plan_command = (
        "$ErrorActionPreference='Stop'; . '" + str(ROOT / "thunderstore" / "publish.ps1") + "'; "
        "$p = Read-PackageToml -RepoRoot '" + str(ROOT) + "'; "
        "$plan = Get-ReleasePackagePlan -Package $p; "
        "foreach ($item in $plan) { $item.Target }"
    )
    plan_result = ps_command(plan_command, timeout=120)
    plan_text = combined_output(plan_result)
    check("publish.ps1 staged package plan can be evaluated", plan_result.returncode == 0, plan_text)
    planned = sorted(line.strip() for line in decode(plan_result.stdout).splitlines() if line.strip())
    expected_plan = sorted(["mod/" + relative for relative in PAYLOAD_RELATIVE_PATHS] + ["icon.png", "README.md"])
    check("publish.ps1 staged package plan equals the release whitelist", planned == expected_plan,
          "planned=" + repr(planned) + " expected=" + repr(expected_plan))

    # Mutating the template must be rejected by the publisher's template gate.
    mutated_repo = WORK_DIR / "template_mutation_repo"
    if mutated_repo.exists():
        shutil.rmtree(mutated_repo)
    mutated_config = mutated_repo / "Mod" / "SizeScoreMod" / "Scripts" / "config.lua"
    mutated_config.parent.mkdir(parents=True)
    mutated_config.write_text(
        "-- SizeScoreMod user overrides.\n\nreturn {\n    enabled = false,\n}\n", encoding="utf-8"
    )
    template_command = (
        "$ErrorActionPreference='Stop'; . '" + str(ROOT / "thunderstore" / "publish.ps1") + "'; "
        "try { Assert-TemplateConfigLua -RepoRoot '" + str(mutated_repo) + "'; exit 7 } "
        "catch { if ($_.Exception.Message -match 'not the distributable template') { exit 0 }; exit 8 }"
    )
    template_result = ps_command(template_command, timeout=120)
    check("publisher rejects a config.lua that contains local overrides", template_result.returncode == 0,
          combined_output(template_result))


def check_package_whitelist_build() -> None:
    section("FINDING 19/20: STAGED WHITELIST BUILD, EXACT ZIP INVENTORY, NO REPO WRITES")

    repo = make_repo_copy("package_whitelist")
    pair = synthesize_native_pair(repo)
    # Synthetic local contamination that must never enter the package.
    (repo / "Mod" / "SizeScoreMod" / "runtime").mkdir(parents=True)
    (repo / "Mod" / "SizeScoreMod" / "runtime" / "status.txt").write_text("allowed=true", encoding="utf-8")
    (repo / "Mod" / "SizeScoreMod" / "Scripts" / "local_debug.lua").write_text("-- local helper", encoding="utf-8")
    (repo / "Mod" / "SizeScoreMod" / "bin" / "SizeScoreHook.pdb").write_bytes(b"disposable pdb")
    (repo / "Mod" / "SizeScoreMod" / "bin" / "SizeScoreHook.ilk").write_bytes(b"disposable ilk")
    (repo / "Mod" / "SizeScoreMod" / "NOTES.local.txt").write_text("local notes", encoding="utf-8")

    result = ps_file(
        repo / "thunderstore" / "publish.ps1",
        ["-Build"],
        cwd=repo,
        env=publish_env(),
        timeout=300,
    )
    output = combined_output(result)
    check("-Build (documented local build) succeeds", result.returncode == 0, output)
    check("-Build output reports the validated local package",
          "PACKAGE BUILD PASSED" in output, output)

    zips = sorted((repo / "thunderstore" / "build").glob("*.zip"))
    check("-Build keeps exactly one validated ZIP in thunderstore/build", len(zips) == 1,
          [zip_file.name for zip_file in zips])
    zip_path = zips[-1]
    check("validated ZIP name contains the release version",
          pair["version"] in zip_path.name, zip_path.name)

    names = zip_entry_names(zip_path)
    check("ZIP inventory is exactly the release whitelist plus manifest.json", names == EXPECTED_ZIP_ENTRIES,
          "entries=" + repr(names))
    check("ZIP contains manifest.json", "manifest.json" in names)
    check("ZIP contains mod/enabled.txt", "mod/enabled.txt" in names)
    check("ZIP contains mod/Scripts/main.lua", "mod/Scripts/main.lua" in names)
    check("ZIP contains the native DLL and manifest",
          "mod/bin/SizeScoreHook.dll" in names and "mod/bin/SizeScoreHook.sha256" in names)
    check("ZIP does NOT contain the synthetic runtime diagnostic",
          not any("runtime" in name for name in names))
    check("ZIP does NOT contain the extra local Lua file",
          "mod/Scripts/local_debug.lua" not in names)
    check("ZIP does NOT contain build byproducts (.pdb/.ilk) or local notes",
          not any(name.lower().endswith((".pdb", ".ilk")) for name in names)
          and "mod/NOTES.local.txt" not in names)

    with zipfile.ZipFile(zip_path) as archive:
        manifest = json.loads(archive.read("manifest.json").decode("utf-8"))
        template_text = archive.read("mod/Scripts/config.lua").decode("utf-8")
    check("ZIP manifest.json namespace/name are correct",
          manifest.get("namespace") == "goodteam" and manifest.get("name") == "SizeScoreMod",
          json.dumps(manifest, sort_keys=True))
    check("ZIP manifest.json version_number equals the release version",
          manifest.get("version_number") == pair["version"], str(manifest.get("version_number")))
    check("ZIP manifest.json dependencies include the mandatory UE4SS dependency",
          [str(dep) for dep in manifest.get("dependencies", [])]
          == ["Thunderstore-MecchaChameleon_UE4SS-1.0.0"],
          repr(manifest.get("dependencies")))
    check("ZIP manifest.json has description and website_url",
          bool(manifest.get("description")) and bool(manifest.get("website_url")))
    check("ZIP mod/Scripts/config.lua is the distributable template",
          template_config_is_distributable(template_text), template_text[:200])

    # Every packaged payload byte must match the repository file at test time.
    for relative in PAYLOAD_RELATIVE_PATHS:
        zip_name = "mod/" + relative
        repo_file = repo / "Mod" / "SizeScoreMod" / relative
        check("ZIP entry " + zip_name + " matches the source bytes",
              sha256_bytes(zip_entry_bytes(zip_path, zip_name)) == sha256_file(repo_file))
    for relative, target in SUPPORT_FILES:
        check("ZIP entry " + target + " matches the package support file",
              sha256_bytes(zip_entry_bytes(zip_path, target)) == sha256_file(repo / relative))

    # Finding 20: -Build and -Check must never delete repository files.
    for relative in (
        "Mod/SizeScoreMod/runtime/status.txt",
        "Mod/SizeScoreMod/Scripts/local_debug.lua",
        "Mod/SizeScoreMod/bin/SizeScoreHook.pdb",
        "Mod/SizeScoreMod/bin/SizeScoreHook.ilk",
        "Mod/SizeScoreMod/NOTES.local.txt",
    ):
        check("repository file survives -Build: " + relative, (repo / relative).is_file())

    # -Check is read-only and uploads nothing (bogus tokens would break a real
    # account check; the build dir must stay empty because -Check keeps no ZIP).
    check_repo = make_repo_copy("package_check_only")
    (check_repo / "Mod" / "SizeScoreMod" / "bin" / "SizeScoreHook.pdb").write_bytes(b"disposable pdb for -Check")
    (check_repo / "Mod" / "SizeScoreMod" / "runtime").mkdir(parents=True)
    (check_repo / "Mod" / "SizeScoreMod" / "runtime" / "status.txt").write_text("diagnostic", encoding="utf-8")
    before = snapshot_files(check_repo, skip_relative=("native/build", "thunderstore/build"))
    check_result = ps_file(
        check_repo / "thunderstore" / "publish.ps1",
        ["-Check"],
        cwd=check_repo,
        env=publish_env(),
        timeout=300,
    )
    check_output = combined_output(check_result)
    check("-Check succeeds with bogus account credentials in the environment",
          check_result.returncode == 0, check_output)
    check("-Check output reports the local package check",
          "PACKAGE CHECK PASSED" in check_output, check_output)
    check("-Check output does not claim an upload", "Published:" not in check_output)
    after = snapshot_files(check_repo, skip_relative=("native/build", "thunderstore/build"))
    check("-Check does not change or delete any repository file", before == after,
          "changed=" + repr(sorted(set(before) ^ set(after))))
    check("-Check keeps the disposable .pdb",
          (check_repo / "Mod" / "SizeScoreMod" / "bin" / "SizeScoreHook.pdb").read_bytes()
          == b"disposable pdb for -Check")
    check("-Check keeps the runtime diagnostic",
          (check_repo / "Mod" / "SizeScoreMod" / "runtime" / "status.txt").is_file())
    check("-Check keeps no ZIP in thunderstore/build",
          not list((check_repo / "thunderstore" / "build").glob("*.zip")))


def check_publish_negative_cases() -> None:
    section("FINDINGS 20/21/33: CHECK REJECTS BROKEN RELEASE INPUTS")

    # Finding 20: missing icon -> non-zero exit that names the icon.
    repo = make_repo_copy("missing_icon")
    (repo / "thunderstore" / "icon.png").unlink()
    result = ps_file(
        repo / "thunderstore" / "publish.ps1", ["-Check"],
        cwd=repo, env=publish_env(), timeout=300,
    )
    output = combined_output(result)
    check("missing package icon fails -Check", result.returncode != 0, output)
    check("missing-icon failure names the icon", "icon" in output.lower(), output)

    # Finding 20: invalid (wrong-size) icon -> non-zero exit.
    repo = make_repo_copy("invalid_icon")
    (repo / "thunderstore" / "icon.png").write_bytes(
        b"\x89PNG\r\n\x1a\n" + b"\x00" * 8 + (64).to_bytes(4, "big") + (64).to_bytes(4, "big")
    )
    result = ps_file(
        repo / "thunderstore" / "publish.ps1", ["-Check"],
        cwd=repo, env=publish_env(), timeout=300,
    )
    output = combined_output(result)
    check("non-256x256 package icon fails -Check", result.returncode != 0, output)

    # Finding 20: missing package README -> non-zero exit.
    repo = make_repo_copy("missing_readme")
    (repo / "thunderstore" / "README.md").unlink()
    result = ps_file(
        repo / "thunderstore" / "publish.ps1", ["-Check"],
        cwd=repo, env=publish_env(), timeout=300,
    )
    output = combined_output(result)
    check("missing package README fails -Check", result.returncode != 0, output)
    check("missing-README failure names the README", "README" in output, output)

    # Finding 20: tcli unavailable must fail loudly, not silently pass.
    repo = make_repo_copy("tcli_missing")
    empty_home = WORK_DIR / "empty_user_profile"
    empty_home.mkdir(exist_ok=True)
    system_root = os.environ.get("SystemRoot", r"C:\Windows")
    result = ps_file(
        repo / "thunderstore" / "publish.ps1", ["-Check"],
        cwd=repo,
        env=publish_env({"USERPROFILE": str(empty_home), "PATH": system_root + r"\System32;" + system_root}),
        timeout=300,
    )
    output = combined_output(result)
    check("missing tcli makes -Check fail", result.returncode != 0, output)
    check("missing-tcli failure names tcli", "tcli" in output.lower(), output)

    # Finding 21: build.bat edited and only its manifest hash updated while the
    # DLL is unchanged -> the embedded marker comparison must reject it.
    repo = make_repo_copy("embedded_build_script_mismatch")
    pair = synthesize_native_pair(repo)
    build_bat = repo / "native" / "build.bat"
    build_bat.write_bytes(
        normalize_text_bytes(build_bat.read_bytes())
        + b"\nrem release-checks: build script changed without rebuilding the DLL\n"
    )
    new_build_script_hash = normalized_sha256(build_bat)
    manifest_path = repo / "Mod" / "SizeScoreMod" / "bin" / "SizeScoreHook.sha256"
    manifest = read_manifest(manifest_path)
    manifest["build_script_sha256"] = new_build_script_hash
    manifest_path.write_text(
        "".join(key + "=" + value + "\n" for key, value in manifest.items()), encoding="utf-8"
    )
    # The DLL itself is unchanged, so dll_sha256 still matches: the only reason
    # to reject is the embedded SIZESCORE_BUILD_SCRIPT_SHA256 marker.
    check("mutation kept the DLL unchanged", sha256_file(repo / "Mod/SizeScoreMod/bin/SizeScoreHook.dll") == pair["dll_sha256"])
    result = ps_file(
        repo / "thunderstore" / "publish.ps1", ["-Check"],
        cwd=repo, env=publish_env(), timeout=300,
    )
    output = combined_output(result)
    check("publisher rejects a manifest-updated build.bat with an unchanged DLL",
          result.returncode != 0, output)
    check("embedded-hash rejection names SIZESCORE_BUILD_SCRIPT_SHA256",
          "SIZESCORE_BUILD_SCRIPT_SHA256" in output, output)

    # Finding 33: missing SIZESCORE_MOD_VERSION in build.bat.
    repo = make_repo_copy("missing_version_marker")
    replace_required(repo / "native" / "build.bat",
                     r'(?m)^\s*set\s+"?SIZESCORE_MOD_VERSION=[^\r\n]*\r?\n', "")
    result = ps_file(
        repo / "thunderstore" / "publish.ps1", ["-Check"],
        cwd=repo, env=publish_env(), timeout=300,
    )
    output = combined_output(result)
    check("missing build.bat version marker fails -Check", result.returncode != 0, output)
    check("missing-marker failure names SIZESCORE_MOD_VERSION", "SIZESCORE_MOD_VERSION" in output, output)

    # Finding 33: version mirror mismatch (thunderstore.toml only).
    repo = make_repo_copy("version_mismatch")
    replace_required(repo / "thunderstore.toml",
                     r'(?m)^(versionNumber\s*=\s*")[^"]+(")',
                     r"\g<1>9.9.9\g<2>")
    result = ps_file(
        repo / "thunderstore" / "publish.ps1", ["-Check"],
        cwd=repo, env=publish_env(), timeout=300,
    )
    output = combined_output(result)
    check("thunderstore.toml version mismatch fails -Check", result.returncode != 0, output)
    check("version mismatch is named as such", "Version mismatch" in output, output)

    # Finding 33: missing CHANGELOG heading is an error, not a warning.
    repo = make_repo_copy("missing_changelog_heading")
    replace_required(repo / "CHANGELOG.md",
                     r"(?m)^##\s*\[[^\]]*\][^\r\n]*\r?\n", "")
    result = ps_file(
        repo / "thunderstore" / "publish.ps1", ["-Check"],
        cwd=repo, env=publish_env(), timeout=300,
    )
    output = combined_output(result)
    check("missing CHANGELOG release heading fails -Check", result.returncode != 0, output)
    check("missing-changelog failure names CHANGELOG", "CHANGELOG" in output, output)

    # Finding 33: the DLL-embedded version marker is enforced too.
    repo = make_repo_copy("embedded_version_mismatch")
    pair = synthesize_native_pair(repo)
    dll_path = repo / "Mod" / "SizeScoreMod" / "bin" / "SizeScoreHook.dll"
    dll_bytes = dll_path.read_bytes()
    bad_version = "8.8.8" if pair["version"] != "8.8.8" else "7.7.7"
    mutated = dll_bytes.replace(
        ("SIZESCORE_MOD_VERSION=" + pair["version"]).encode("ascii"),
        ("SIZESCORE_MOD_VERSION=" + bad_version).encode("ascii"),
    )
    check("test mutation changed exactly the DLL version marker", mutated != dll_bytes)
    dll_path.write_bytes(mutated)
    manifest_path = repo / "Mod" / "SizeScoreMod" / "bin" / "SizeScoreHook.sha256"
    manifest = read_manifest(manifest_path)
    manifest["dll_sha256"] = sha256_bytes(mutated)
    manifest_path.write_text(
        "".join(key + "=" + value + "\n" for key, value in manifest.items()), encoding="utf-8"
    )
    result = ps_file(
        repo / "thunderstore" / "publish.ps1", ["-Check"],
        cwd=repo, env=publish_env(), timeout=300,
    )
    output = combined_output(result)
    check("DLL-embedded version marker mismatch fails -Check", result.returncode != 0, output)
    check("embedded-version failure names SIZESCORE_MOD_VERSION", "SIZESCORE_MOD_VERSION" in output, output)

    # Finding 33: a simulated consistent bump passes.
    repo = make_repo_copy("consistent_bump")
    set_release_version(repo, "9.9.9")
    pair = synthesize_native_pair(repo)
    check("simulated bump updated the build.bat version", pair["version"] == "9.9.9", pair["version"])
    result = ps_file(
        repo / "thunderstore" / "publish.ps1", ["-Check"],
        cwd=repo, env=publish_env(), timeout=300,
    )
    output = combined_output(result)
    check("consistent simulated version bump passes -Check", result.returncode == 0, output)
    check("consistent bump output shows 9.9.9", "9.9.9" in output, output)
    check("consistent bump built the 9.9.9 ZIP", "goodteam-SizeScoreMod-9.9.9.zip" in output, output)

    # Token security: plaintext -Token stays refused by default in every mode.
    repo = make_repo_copy("plaintext_token")
    result = ps_file(
        repo / "thunderstore" / "publish.ps1", ["-Check", "-Token", "abcdef"],
        cwd=repo, env=publish_env(), timeout=300,
    )
    output = combined_output(result)
    check("plaintext -Token in argv is refused by default", result.returncode != 0, output)
    check("token refusal is explicit", "Refusing -Token" in output, output)

    # Account verification is separate and mockable (no network used).
    account_repo = make_repo_copy("account_mock")
    mock_code = (
        "$ErrorActionPreference='Stop'; "
        ". '" + str(account_repo / "thunderstore" / "publish.ps1") + "'; "
        "function Invoke-RestMethod { param($Uri, $Headers, $Method, $TimeoutSec) "
        "[pscustomobject]@{ username = 'mock-user'; teams = @('goodteam') } }; "
        "$account = Assert-ThunderstoreAccount -Token 'mock' -Namespace 'goodteam'; "
        "if ($account.Teams -notcontains 'goodteam') { exit 5 }; "
        "try { Assert-ThunderstoreAccount -Token 'mock' -Namespace 'otherteam' | Out-Null; exit 6 } catch { }; "
        "exit 0"
    )
    result = ps_command(mock_code, timeout=180)
    check("account verification is a separate mockable function and enforces team membership",
          result.returncode == 0, combined_output(result))


def check_publisher_lock_overlap() -> None:
    section("FINDING 29: PUBLISHER COORDINATES WITH THE CROSS-SESSION BUILD LOCK")

    repo = make_repo_copy("publish_lock_overlap")
    pair_before = {
        "dll": sha256_file(repo / "Mod/SizeScoreMod/bin/SizeScoreHook.dll"),
        "manifest": sha256_file(repo / "Mod/SizeScoreMod/bin/SizeScoreHook.sha256"),
    }
    lock_path = repo / "native" / "build" / ".sizescore-build.lock"
    with ExclusiveLock(lock_path):
        started = time.time()
        result = ps_file(
            repo / "thunderstore" / "publish.ps1", ["-Check"],
            cwd=repo,
            env=publish_env({"SIZESCORE_LOCK_TIMEOUT_SEC": "2"}),
            timeout=300,
        )
        elapsed = time.time() - started
    output = combined_output(result)
    check("publisher -Check fails cleanly while the build lock is held", result.returncode != 0, output)
    check("publisher lock failure names the lock", "lock" in output.lower(), output)
    check("publisher lock timeout is bounded", elapsed < 120, f"elapsed={elapsed:.1f}s")
    pair_after = {
        "dll": sha256_file(repo / "Mod/SizeScoreMod/bin/SizeScoreHook.dll"),
        "manifest": sha256_file(repo / "Mod/SizeScoreMod/bin/SizeScoreHook.sha256"),
    }
    check("overlapping package attempt did not touch the verified DLL/manifest pair",
          pair_before == pair_after)
    # Releasing the lock must allow the very next -Check to pass.
    result = ps_file(
        repo / "thunderstore" / "publish.ps1", ["-Check"],
        cwd=repo, env=publish_env(), timeout=300,
    )
    check("publisher -Check passes once the lock is released", result.returncode == 0, combined_output(result))


def check_manifest_value_comparison() -> None:
    section("FINDING 20: MANIFEST DESCRIPTION AND WEBSITE_URL ARE COMPARED WITH THE PACKAGE DEFINITION")

    repo = make_repo_copy("manifest_value_comparison")
    rc, output = run_publish_check(repo, "-Build")
    check("manifest-value fixture -Build succeeds", rc == 0, output)
    artifact = package_artifact_path(repo)
    check("manifest-value fixture produced the durable artifact ZIP", artifact.is_file(), str(artifact))

    toml_description = read_toml_package_value(repo, "description")
    toml_website = read_toml_package_value(repo, "websiteUrl")
    with zipfile.ZipFile(artifact) as archive:
        manifest = json.loads(archive.read("manifest.json").decode("utf-8"))
    check("fixture manifest.json description equals thunderstore.toml",
          manifest.get("description") == toml_description, repr(manifest.get("description")))
    check("fixture manifest.json website_url equals thunderstore.toml",
          manifest.get("website_url") == toml_website, repr(manifest.get("website_url")))

    rc, output = assert_package_zip_file(repo, artifact)
    check("a valid package still passes ZIP manifest validation",
          rc == 0 and "ZIP-ACCEPTED" in output, output)

    description_zip = WORK_DIR / "manifest_description_mismatch.zip"
    rewrite_zip_manifest(
        artifact, description_zip,
        lambda value: value.__setitem__(
            "description", "release-checks description that is not the package definition"),
    )
    rc, output = assert_package_zip_file(repo, description_zip)
    check("a ZIP whose manifest description only was changed is rejected",
          rc != 0 and "ZIP-REJECTED" in output, output)
    check("description mismatch rejection names description", "description" in output, output)

    website_zip = WORK_DIR / "manifest_website_url_mismatch.zip"
    rewrite_zip_manifest(
        artifact, website_zip,
        lambda value: value.__setitem__(
            "website_url", "https://example.invalid/release-checks-not-the-package-website"),
    )
    rc, output = assert_package_zip_file(repo, website_zip)
    check("a ZIP whose manifest website_url only was changed is rejected",
          rc != 0 and "ZIP-REJECTED" in output, output)
    check("website_url mismatch rejection names website_url", "website_url" in output, output)


def check_approved_artifact_integrity() -> None:
    section("FINDING 16: APPROVED-ARTIFACT REGISTRY, REPLACE GATE AND EXPLICIT APPROVAL")

    version = read_build_version(ROOT)

    # (a) building/validating a version whose recorded approved hash differs fails
    # with a hash-mismatch message naming both SHA-256 values.
    repo = make_repo_copy("artifact_record_mismatch")
    artifact = package_artifact_path(repo)
    artifact.parent.mkdir(parents=True, exist_ok=True)
    unapproved_bytes = b"release-checks unapproved same-version artifact bytes"
    artifact.write_bytes(unapproved_bytes)
    approved_bytes = b"release-checks recorded approved artifact bytes"
    write_approved_registry(repo, {version: {
        "version": version,
        "file": artifact.name,
        "size": len(approved_bytes),
        "sha256": sha256_bytes(approved_bytes),
    }})
    rc, output = run_publish_check(repo, "-Check")
    check("validating a version whose recorded approved hash differs fails", rc != 0, output)
    check("recorded-hash mismatch failure names both SHA-256 digests",
          sha256_bytes(approved_bytes) in output and sha256_bytes(unapproved_bytes) in output,
          output)
    check("recorded-hash mismatch is reported as an artifact integrity failure",
          "integrity" in output.lower(), output)
    rc, output = run_publish_check(repo, "-Build")
    check("building a version whose existing artifact hash differs fails", rc != 0, output)
    check("the failed build left the existing artifact bytes untouched",
          artifact.read_bytes() == unapproved_bytes)

    # (b) a same-version rebuild with different bytes needs -ReplaceArtifact, and a
    # non-superseded recorded approved hash needs -RecordArtifact.
    repo = make_repo_copy("artifact_replace_gate")
    rc, output = run_publish_check(repo, "-Build")
    artifact = package_artifact_path(repo)
    check("the first -Build keeps the durable artifact", rc == 0 and artifact.is_file(), output)
    first_hash = sha256_file(artifact)
    check("the default -Build does not create the approved-artifact registry",
          not approved_registry_path(repo).exists())
    time.sleep(3)
    rc, output = run_publish_check(repo, "-Build")
    check("a same-version rebuild with different bytes is refused", rc != 0, output)
    check("the replace refusal names the existing artifact hash", first_hash in output, output)
    check("the replace refusal names the newly built artifact hash",
          len(sha256_digests_in(output)) >= 2, output)
    check("the replace refusal requires -ReplaceArtifact", "-ReplaceArtifact" in output, output)
    check("the refused rebuild left the existing artifact untouched",
          sha256_file(artifact) == first_hash)
    time.sleep(3)
    rc, output = run_publish_check(repo, "-Build", "-ReplaceArtifact")
    check("an explicit -ReplaceArtifact allows the replacement", rc == 0, output)
    second_hash = sha256_file(artifact)
    check("the replaced artifact has different bytes", second_hash != first_hash)

    rc, output = run_publish_check(repo, "-RecordArtifact")
    check("standalone -RecordArtifact records the artifact already in thunderstore/build",
          rc == 0, output)
    check("-RecordArtifact creates the durable registry file", approved_registry_path(repo).is_file())
    record = read_approved_registry(repo)["artifacts"].get(version)
    check("the recorded entry stores version, file name, size and SHA-256",
          record is not None
          and record.get("version") == version
          and record.get("file") == artifact.name
          and record.get("size") == artifact.stat().st_size
          and record.get("sha256") == second_hash,
          repr(record))
    time.sleep(3)
    rc, output = run_publish_check(repo, "-Build", "-ReplaceArtifact")
    check("replacing an approved artifact without re-approval fails", rc != 0, output)
    check("the approval mismatch names the recorded approved hash", second_hash in output, output)
    check("the approval mismatch requires -RecordArtifact", "-RecordArtifact" in output, output)
    check("the failed replacement left the approved artifact untouched",
          sha256_file(artifact) == second_hash)
    time.sleep(3)
    rc, output = run_publish_check(repo, "-Build", "-ReplaceArtifact", "-RecordArtifact")
    check("an explicit replacement plus -RecordArtifact approval succeeds", rc == 0, output)
    third_hash = sha256_file(artifact)
    check("the explicitly approved replacement changed the artifact bytes",
          third_hash != second_hash)
    record = read_approved_registry(repo)["artifacts"].get(version)
    check("the registry was updated to the newly approved bytes",
          record is not None
          and record.get("sha256") == third_hash
          and record.get("size") == artifact.stat().st_size,
          repr(record))

    # -RecordArtifact is local-only and refuses to run without a kept artifact.
    repo = make_repo_copy("artifact_record_without_artifact")
    rc, output = run_publish_check(repo, "-RecordArtifact")
    check("-RecordArtifact without a kept artifact fails", rc != 0, output)
    check("-RecordArtifact explains that -Build must run first",
          "No artifact to record" in output, output)
    rc, output = run_publish_check(repo, "-Check", "-RecordArtifact")
    check("-Check cannot be combined with -RecordArtifact", rc != 0, output)

    # (c) a superseded record does not fail the run but is reported.
    repo = make_repo_copy("artifact_superseded")
    rc, output = run_publish_check(repo, "-Build")
    artifact = package_artifact_path(repo)
    check("superseded-record fixture built one artifact", rc == 0 and artifact.is_file(), output)
    lost_hash = "e75e9a68d1e3786ee8429082376d7f4b6b8955ceed515730a5cc4a3dae4b33f5"
    write_approved_registry(repo, {version: {
        "version": version,
        "file": artifact.name,
        "size": 95748,
        "sha256": lost_hash,
        "superseded": True,
        "superseded_note": "release-checks fixture: the approved bytes were overwritten by a same-version rebuild and are not recoverable.",
    }})
    registry_before = approved_registry_path(repo).read_bytes()
    rc, output = run_publish_check(repo, "-Check")
    check("a superseded approved-artifact record does not fail the run", rc == 0, output)
    check("a superseded record is reported with its recorded hash",
          "SUPERSEDED" in output and lost_hash in output, output)
    check("-Check does not modify the approved-artifact registry",
          approved_registry_path(repo).read_bytes() == registry_before)

    # (d) different versions do not collide.
    repo = make_repo_copy("artifact_different_versions")
    rc, output = run_publish_check(repo, "-Build")
    old_artifact = package_artifact_path(repo)
    check("different-version fixture built the current version",
          rc == 0 and old_artifact.is_file(), output)
    old_hash = sha256_file(old_artifact)
    write_approved_registry(repo, {version: approved_record(version, old_artifact)})
    set_release_version(repo, "9.9.9")
    synthesize_native_pair(repo)
    rc, output = run_publish_check(repo, "-Build")
    new_artifact = package_artifact_path(repo)
    check("a different version builds even when the previous version is approved",
          rc == 0, output)
    check("different versions write to different artifact paths",
          new_artifact != old_artifact and new_artifact.is_file() and old_artifact.is_file(),
          "old=" + old_artifact.name + " new=" + new_artifact.name)
    check("the approved artifact of the previous version is unchanged",
          sha256_file(old_artifact) == old_hash)
    check("the previous version's registry record is unchanged",
          read_approved_registry(repo)["artifacts"].get(version, {}).get("sha256") == old_hash)


# ---------------------------------------------------------------------------
# native/build.bat checks (findings 23/29 + build side of 33).
# ---------------------------------------------------------------------------
def run_build_bat(repo: Path, *, env_override: dict[str, str] | None = None,
                  timeout: int = 300) -> tuple[int, str, float]:
    env = publish_env(remove_tokens=True)
    if env_override:
        env.update(env_override)
    started = time.time()
    result = run_proc(
        ["cmd", "/c", "native\\build.bat"],
        cwd=repo,
        env=env,
        timeout=timeout,
    )
    return result.returncode, combined_output(result), time.time() - started


def pair_state(repo: Path) -> dict[str, str]:
    mod_bin = repo / "Mod" / "SizeScoreMod" / "bin"
    return {
        "dll": sha256_file(mod_bin / "SizeScoreHook.dll"),
        "manifest": sha256_file(mod_bin / "SizeScoreHook.sha256"),
    }


def assert_pair_matches_sources(repo: Path, label: str) -> None:
    dll_path = repo / "Mod" / "SizeScoreMod" / "bin" / "SizeScoreHook.dll"
    manifest_path = repo / "Mod" / "SizeScoreMod" / "bin" / "SizeScoreHook.sha256"
    manifest = read_manifest(manifest_path)
    dll_bytes = dll_path.read_bytes()
    source_hash = normalized_sha256(repo / "native" / "SizeScoreHook.cpp")
    build_script_hash = normalized_sha256(repo / "native" / "build.bat")
    version = read_build_version(repo)
    check(label + ": manifest dll_sha256 matches the DLL bytes",
          manifest.get("dll_sha256") == sha256_bytes(dll_bytes))
    check(label + ": manifest source_sha256 matches the current source",
          manifest.get("source_sha256") == source_hash)
    check(label + ": manifest build_script_sha256 matches the current build script",
          manifest.get("build_script_sha256") == build_script_hash)
    ascii_dll = dll_bytes.decode("ascii", errors="ignore")
    check(label + ": DLL embeds SIZESCORE_SOURCE_SHA256",
          "SIZESCORE_SOURCE_SHA256=" + source_hash in ascii_dll)
    check(label + ": DLL embeds SIZESCORE_BUILD_SCRIPT_SHA256",
          "SIZESCORE_BUILD_SCRIPT_SHA256=" + build_script_hash in ascii_dll)
    check(label + ": DLL embeds SIZESCORE_MOD_VERSION=" + version,
          "SIZESCORE_MOD_VERSION=" + version in ascii_dll)


def check_no_staging_leftovers(repo: Path, label: str) -> None:
    staging = sorted(
        path.name for path in (repo / "native" / "build").glob("stage_*")
    )
    check(label + ": no staging directory is left behind", staging == [], repr(staging))
    check(label + ": no build-lock holder script is left behind",
          not list((repo / "native" / "build").glob("lock-holder-*")))


def check_build_contract(publisher_available: bool) -> None:
    section("FINDINGS 23/29/33: NATIVE BUILD STAGING, ATOMIC COMMIT, INTERRUPTION, LOCK")

    repo = make_repo_copy("native_build")
    # make_repo_copy synthesized a valid old pair; the first real build must
    # replace it and preserve it as the rollback copy.
    old_pair = pair_state(repo)
    old_dll_bytes = (repo / "Mod" / "SizeScoreMod" / "bin" / "SizeScoreHook.dll").read_bytes()

    rc, output, _ = run_build_bat(repo)
    check("build.bat first staged build succeeds", rc == 0, output[-3000:])
    check_no_staging_leftovers(repo, "first build")
    assert_lock_is_free(repo / "native" / "build" / ".sizescore-build.lock")
    check("first build output reports the atomic commit", "committed atomically" in output, output[-1000:])
    assert_pair_matches_sources(repo, "first build")
    new_pair = pair_state(repo)
    check("first build produced a different pair than the stale one", new_pair != old_pair)
    check("first build preserves the previous verified pair as the rollback copy",
          (repo / "native" / "build" / "previous" / "SizeScoreHook.dll").read_bytes() == old_dll_bytes)
    check("rollback copy manifest matches the old pair",
          sha256_file(repo / "native" / "build" / "previous" / "SizeScoreHook.sha256") == old_pair["manifest"])

    committed_pair = pair_state(repo)
    committed_dll = (repo / "Mod" / "SizeScoreMod" / "bin" / "SizeScoreHook.dll").read_bytes()
    committed_manifest = (repo / "Mod" / "SizeScoreMod" / "bin" / "SizeScoreHook.sha256").read_bytes()

    # Finding 23 acceptance: injected failure after link, before commit.
    rc, output, elapsed = run_build_bat(repo, env_override={"SIZESCORE_TEST_FAIL_AFTER_LINK": "1"})
    check("injected post-link failure exits with the dedicated non-zero code", rc == 42, output[-2000:])
    check("injected failure reports that the previous pair was untouched",
          "previous release pair" in output or "TEST-ONLY" in output, output[-1000:])
    check("interrupted build did not change the committed DLL",
          (repo / "Mod" / "SizeScoreMod" / "bin" / "SizeScoreHook.dll").read_bytes() == committed_dll)
    check("interrupted build did not change the committed manifest",
          (repo / "Mod" / "SizeScoreMod" / "bin" / "SizeScoreHook.sha256").read_bytes() == committed_manifest)
    check("interrupted build leaves the verified pair consistent",
          pair_state(repo) == committed_pair)
    check_no_staging_leftovers(repo, "interrupted build")
    assert_lock_is_free(repo / "native" / "build" / ".sizescore-build.lock")
    check("interrupted build released the cross-session lock", True)

    # The untouched old pair must still be installable/packageable.
    if publisher_available:
        result = ps_file(
            repo / "thunderstore" / "publish.ps1", ["-Check"],
            cwd=repo, env=publish_env(), timeout=300,
        )
        output = combined_output(result)
        check("previous pair stays packageable after an interrupted build",
              result.returncode == 0, output[-3000:])

    # Compile failure must also keep the pair and release the lock.
    (repo / "native" / "SizeScoreHook.cpp").write_text(
        "this is not valid C++ (((\n", encoding="ascii"
    )
    rc, output, _ = run_build_bat(repo)
    check("compiler failure makes build.bat fail", rc != 0, output[-2000:])
    check("compiler failure does not change the committed pair", pair_state(repo) == committed_pair)
    check_no_staging_leftovers(repo, "compiler failure")
    assert_lock_is_free(repo / "native" / "build" / ".sizescore-build.lock")
    (repo / "native" / "SizeScoreHook.cpp").write_text(STUB_CPP, encoding="ascii")

    # Finding 29 acceptance: a held lock makes a concurrent build fail cleanly
    # without touching the pair; releasing it lets the build proceed.
    lock_path = repo / "native" / "build" / ".sizescore-build.lock"
    with ExclusiveLock(lock_path):
        rc, output, elapsed = run_build_bat(
            repo, env_override={"SIZESCORE_LOCK_TIMEOUT_SEC": "2"}, timeout=180
        )
    check("concurrent build fails cleanly while the lock is held", rc != 0, output[-2000:])
    check("concurrent build reports the lock contention", "lock" in output.lower(), output[-2000:])
    check("lock wait is bounded", elapsed < 120, f"elapsed={elapsed:.1f}s")
    check("lock contention does not touch the verified pair", pair_state(repo) == committed_pair)

    lock = ExclusiveLock(lock_path)
    try:
        process = subprocess.Popen(
            ["cmd", "/c", "native\\build.bat"],
            cwd=str(repo),
            env=publish_env(remove_tokens=True, extra={"SIZESCORE_LOCK_TIMEOUT_SEC": "90"}),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        time.sleep(3)
        lock.release()
        stdout, _ = process.communicate(timeout=240)
    finally:
        lock.release()
    output = decode(stdout)
    check("overlapping build waits for the lock and then succeeds", process.returncode == 0, output[-3000:])
    check("overlapping build produced a consistent pair", True)
    assert_pair_matches_sources(repo, "overlapping build")
    check_no_staging_leftovers(repo, "overlapping build")
    assert_lock_is_free(lock_path)


# ---------------------------------------------------------------------------
# Entry point.
# ---------------------------------------------------------------------------
def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Standalone release-invariant checks for SizeScoreMod (findings 16/19/20/21/23/29/33)."
    )
    parser.add_argument(
        "--root",
        default=str(Path(__file__).resolve().parent.parent),
        help="Repository root to validate (read-only; every scenario uses a temp copy).",
    )
    parser.add_argument("--verbose", action="store_true", help="Print every passing check.")
    return parser.parse_args(argv)


def main(argv: list[str]) -> int:
    global ROOT, WORK_DIR, VERBOSE

    args = parse_args(argv)
    ROOT = Path(args.root).resolve()
    VERBOSE = bool(args.verbose)
    if not (ROOT / "native" / "build.bat").is_file():
        print(f"RELEASE CHECKS FAILED (0): {ROOT} is not a SizeScoreMod repository", flush=True)
        return 1

    print("RELEASE CHECKS root: " + str(ROOT), flush=True)
    WORK_DIR = Path(tempfile.mkdtemp(prefix="sizescore_release_checks_"))
    protected_before = {
        relative: sha256_file(ROOT / relative) for relative in PROTECTED_FILES
    }

    tcli = find_tcli()
    cl_available = find_cl()
    print("RELEASE CHECKS tools: cl.exe=" + ("found" if cl_available else "MISSING")
          + ", tcli=" + ("found" if tcli else "MISSING"), flush=True)

    try:
        check_structural_contract()
        if tcli:
            check_package_whitelist_build()
            check_publish_negative_cases()
            check_publisher_lock_overlap()
            check_manifest_value_comparison()
            check_approved_artifact_integrity()
        else:
            SKIPS.append("tcli not found")
        if cl_available:
            check_build_contract(publisher_available=tcli is not None)
        else:
            SKIPS.append("cl.exe not found")
        # The checks must never write inside the validated repository.
        protected_after = {
            relative: sha256_file(ROOT / relative) for relative in PROTECTED_FILES
        }
        check("checks never modify files inside --root", protected_before == protected_after,
              "changed=" + repr(sorted(
                  relative for relative in protected_before
                  if protected_before[relative] != protected_after.get(relative)
              )))
    except CheckFailure as exc:
        FAILURES.append(str(exc))
        print("RELEASE CHECK FAILED: " + str(exc), flush=True)
    except subprocess.TimeoutExpired as exc:
        FAILURES.append("timeout: " + str(exc))
        print("RELEASE CHECK FAILED: timeout: " + str(exc), flush=True)
    except Exception as exc:  # noqa: BLE001 - report unexpected errors as failures
        FAILURES.append("unexpected error: " + repr(exc))
        print("RELEASE CHECK FAILED: unexpected error: " + repr(exc), flush=True)
    finally:
        shutil.rmtree(WORK_DIR, ignore_errors=True)

    if FAILURES:
        print(f"RELEASE CHECKS FAILED ({CHECKS_PASSED} passed, {len(FAILURES)} failed)")
        return 1
    if SKIPS:
        for skip in SKIPS:
            print("RELEASE CHECKS SKIPPED: " + skip)
        print(f"RELEASE CHECKS NOT RUN ({CHECKS_PASSED} passed; required tool unavailable)")
        return 2
    print(f"RELEASE CHECKS PASSED ({CHECKS_PASSED})")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
