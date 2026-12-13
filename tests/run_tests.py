"""SizeScoreMod test runner.

Runs, in order:
  1. Lua syntax + shipped-config validation (lupa).
  2. Pure Lua unit tests (tests/test_size_math.lua) with EXACT check-count checks.
  3. Lua integration tests (tests/test_main_integration.lua) with isolated
     per-environment Mod-tree copies and EXACT check-count checks.
  4. Native C++ hook tests (tests/test_native_hook.cpp) with an EXACT scenario
     count (AUDIT_v3 HIGH-8) and the Lua<->native canonical checksum round trip.
  5. UE4SS registration mock tests with the EXACT mock-mode set {1,2,3,4,5}
     (AUDIT_v3 MED-23).
  6. Optional real UE4SS.dll PE-export gate (only via SIZESCORE_GAME_DIR/--game-dir;
     AUDIT_v3 LOW-17(c)).
  7. DLL freshness / manifest / version consistency gates (AUDIT_v3 CRIT-2:
     hard failure; --allow-stale-dll downgrades to exit code 3).
  8. PowerShell installer scenario suite (install/upgrade/rollback/uninstall,
     including AUDIT_v3 CRIT-1 backup recovery).

Exit codes (AUDIT_v3 CRIT-2):
  0 = clean run, or run with only environment OPTIONAL_GATE_SKIPS.
  2 = downgraded integrity warnings or FATAL_GATE_SKIPS (NOT release-grade).
  3 = --allow-stale-dll was used and the checked-in DLL is stale.

Usage:
  python tests/run_tests.py [--allow-stale-dll] [--game-dir PATH]
"""

from __future__ import annotations

import argparse
import atexit
import ctypes
import hashlib
import locale
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from types import SimpleNamespace
from typing import Optional

ROOT = Path(__file__).resolve().parent.parent
MOD_ROOT = ROOT / "Mod" / "SizeScoreMod"


def require(cond: bool, message: str) -> None:
    """Explicit assertion that survives `python -O` (AUDIT_v3 NIT-8)."""
    if not cond:
        raise AssertionError(message)


# ---------------------------------------------------------------------------
# CLI (AUDIT_v3 CRIT-2 / LOW-17c)
# ---------------------------------------------------------------------------
def parse_args(argv: Optional[list[str]] = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="SizeScoreMod test suite (Lua + native C++ + installer).",
        allow_abbrev=False,
    )
    parser.add_argument(
        "--allow-stale-dll",
        action="store_true",
        help=(
            "Downgrade the checked-in-DLL freshness gate to a warning and exit 3. "
            "Without this flag a stale/inconsistent DLL is a hard failure. "
            "The results are NOT release-grade."
        ),
    )
    parser.add_argument(
        "--game-dir",
        default=None,
        help=(
            "Path to the MECCHA CHAMELEON installation (for the real UE4SS.dll "
            "PE-export gate). Defaults to $SIZESCORE_GAME_DIR. When neither is set "
            "the gate is an optional skip; when a game dir IS set the gate is "
            "mandatory."
        ),
    )
    return parser.parse_args(argv)


ARGS = parse_args()

# Timeouts: never let a hung child process hang CI forever.
DEFAULT_TIMEOUT = 120
BUILD_TIMEOUT = 300
TEST_TIMEOUT = 300

# ---------------------------------------------------------------------------
# EXACT counts (AUDIT_v3 HIGH-8/HIGH-9/MED-23; CROSS-FILE CONTRACT #8).
# These are not minimums: a count that differs from the printed one fails.
# ---------------------------------------------------------------------------
SIZE_MATH_CHECKS_EXPECTED = 264
MAIN_INTEGRATION_CHECKS_EXPECTED = 404
NATIVE_SCENARIOS_EXPECTED = 39
INSTALLER_SCENARIOS_EXPECTED = 32
UE4SS_MOCK_MODES_EXPECTED = {1, 2, 3, 4, 5}
INTEGRATION_ENV_COUNT = 35
# AUDIT-22: exact count printed by tests/release_checks.py ("RELEASE CHECKS PASSED (n)").
RELEASE_CHECKS_EXPECTED = 234

# CROSS-FILE CONTRACT #1: single source of truth for the release version.
EXPECTED_VERSION = "1.1.4"
# CROSS-FILE CONTRACT #2: canonical IPC checksum golden payload/vector.
GOLDEN_CONFIG_DATA_LINES = [
    "config_gen=1",
    "hu_fn=1234",
    "ps_prop=0",
    "pts_prop=0",
    "enabled=0",
    "rounding=carry",
    "min_points=1",
]
GOLDEN_CONFIG_CHECKSUM = "9a22503b"
# The "naive" checksum (trailing spaces/tabs NOT stripped) over the same data
# lines; the native verifier must REJECT it (proves real normalization).
GOLDEN_CONFIG_NAIVE_CHECKSUM = "39c7eea3"

# Skip bookkeeping (AUDIT_v3 CRIT-2): two DISTINCT classes of skip.
OPTIONAL_GATE_SKIPS: list[str] = []  # environment not available (no game dir etc.)
FATAL_GATE_SKIPS: list[str] = []  # integrity gate that could not run
SUMMARY_WARNINGS: list[str] = []  # downgraded gates (NOT release-grade)
STALE_DLL_ALLOWED = False

_GOLDEN_TMP_DIR = tempfile.mkdtemp(prefix="sizescore_golden_")
atexit.register(shutil.rmtree, _GOLDEN_TMP_DIR, True)


def _decode_stream(data: Optional[bytes]) -> str:
    """Decode subprocess output without ever raising (AUDIT_v3 NIT-8).

    Windows PowerShell 5.1 writes redirected output in the OEM console codepage,
    while Python children write UTF-8/native; try the likely encodings and only
    fall back to utf-8 with errors='replace'.
    """
    if not data:
        return ""
    for encoding in ("utf-8", locale.getpreferredencoding(False) or "cp1252", "cp866", "cp1251"):
        try:
            return data.decode(encoding)
        except (UnicodeDecodeError, LookupError):
            continue
    return data.decode("utf-8", errors="replace")


def _decode_partial(value: object) -> str:
    if value is None:
        return ""
    if isinstance(value, bytes):
        return _decode_stream(value)
    return str(value)


def run_proc(
    cmd: list[str],
    *,
    timeout: int = DEFAULT_TIMEOUT,
    cwd: Optional[Path] = None,
    what: str = "",
) -> SimpleNamespace:
    """subprocess.run wrapper with a mandatory timeout and robust decoding."""
    label = what or " ".join(str(part) for part in cmd[:3])
    try:
        completed = subprocess.run(
            cmd,
            capture_output=True,
            timeout=timeout,
            cwd=str(cwd) if cwd is not None else None,
            check=False,
        )
    except subprocess.TimeoutExpired as exc:
        out = _decode_partial(exc.stdout)
        err = _decode_partial(exc.stderr)
        print(
            f"TIMEOUT: '{label}' did not finish within {timeout}s; partial output follows:",
            file=sys.stderr,
        )
        if out:
            print("--- partial stdout ---")
            print(out[-4000:])
        if err:
            print("--- partial stderr ---", file=sys.stderr)
            print(err[-4000:], file=sys.stderr)
        raise RuntimeError(f"Command timed out after {timeout}s: {label}")
    return SimpleNamespace(
        returncode=completed.returncode,
        stdout=_decode_stream(completed.stdout),
        stderr=_decode_stream(completed.stderr),
    )


def ps_call(command: str, *, timeout: int = DEFAULT_TIMEOUT, what: str = "powershell") -> SimpleNamespace:
    return run_proc(
        ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", command],
        timeout=timeout,
        what=what,
    )


def ps_exit(command: str) -> int:
    """Runs a PowerShell one-liner and returns the raw exit code (probe helper)."""
    res = ps_call(command, what="powershell-probe")
    return res.returncode


# The suite requires Windows + Windows PowerShell 5.1 + MSVC, as documented in
# README ("Сборка из исходников и тесты"). Fail with an explicit message instead
# of an obscure FileNotFoundError, but never silently skip the native/installer
# gates.
def require_windows_powershell() -> None:
    if os.name != "nt":
        raise RuntimeError(
            "This test suite requires Windows (Windows PowerShell 5.1 + MSVC x64 + lupa). "
            "See README.md, section 'Сборка из исходников и тесты'."
        )
    if shutil.which("powershell.exe") is None:
        raise RuntimeError(
            "powershell.exe (Windows PowerShell 5.1) was not found on PATH. "
            "The installer tests and native registration tests need it; see README.md."
        )


def fnv1a_32_canonical(lines: list[str]) -> str:
    """Independent Python reference for the CROSS-FILE CONTRACT #2 checksum."""
    h = 2166136261
    for raw in lines:
        line = raw[:-1] if raw.endswith("\r") else raw
        line = line.rstrip(" \t")
        if line == "" or line.startswith("#") or line.startswith("checksum="):
            continue
        for byte in line.encode("utf-8"):
            h = ((h ^ byte) * 16777619) & 0xFFFFFFFF
        h = ((h ^ 10) * 16777619) & 0xFFFFFFFF
    return "%08x" % h


def build_golden_config_payload() -> bytes:
    """Same bytes hashed by Lua (M.fnv1a_32_lines) and the native verifier."""
    return (
        b"# SizeScoreMod canonical IPC checksum round-trip payload\r\n"
        b"\r\n"
        b"config_gen=1\r\n"
        b"hu_fn=1234  \r\n"
        b"  \t\r\n"
        b"# comment with trailing spaces   \r\n"
        b"ps_prop=0\r\n"
        b"pts_prop=0\r\n"
        b"enabled=0\t\t\r\n"
        b"rounding=carry\r\n"
        b"checksum=" + GOLDEN_CONFIG_CHECKSUM.encode("ascii") + b"\r\n"
        b"min_points=1 \t"
    )


def get_golden_payload_path() -> Path:
    path = Path(_GOLDEN_TMP_DIR) / "golden_config.txt"
    if not path.is_file():
        path.write_bytes(build_golden_config_payload())
    return path


require_windows_powershell()

# Sanity-check the independent Python checksum reference against the hardcoded
# golden before using it (a typo in the vector must not silently weaken the test).
require(
    fnv1a_32_canonical(GOLDEN_CONFIG_DATA_LINES) == GOLDEN_CONFIG_CHECKSUM,
    "Python canonical FNV reference disagrees with the hardcoded golden checksum",
)
GOLDEN_PAYLOAD_PATH = get_golden_payload_path()

try:
    from lupa import LuaRuntime
except ImportError:
    sys.stderr.write(
        "ERROR: Python dependency 'lupa' is not installed.\n"
        "Install test dependencies with:\n"
        "  pip install -r tests/requirements.txt\n"
    )
    sys.exit(1)


lua = LuaRuntime()

# ---------------------------------------------------------------------------
# 1. Syntax check all Lua files shipped in Mod/SizeScoreMod/Scripts
# ---------------------------------------------------------------------------
for lua_file in sorted((MOD_ROOT / "Scripts").glob("*.lua")):
    path_str = str(lua_file).replace("\\", "/")
    try:
        lua.execute(f"assert(loadfile({path_str!r}))")
    except Exception as exc:  # noqa: BLE001 - lupa raises generic LuaError
        raise RuntimeError(f"Lua syntax error in {lua_file.name}: {exc}") from exc
    print(f"SYNTAX OK: {lua_file.name}")

# ---------------------------------------------------------------------------
# 2. Validate shipped defaults (config_defaults.lua) with the full validator
# ---------------------------------------------------------------------------
math_path = str(MOD_ROOT / "Scripts" / "size_math.lua").replace("\\", "/")
cfg_path = str(MOD_ROOT / "Scripts" / "config_defaults.lua").replace("\\", "/")
try:
    cfg = lua.eval(f"dofile({cfg_path!r})")
    require(cfg["enabled"] is True, "config_defaults.enabled must be true")
    require(cfg["rounding"] == "carry", "config_defaults.rounding must be 'carry'")
    require(cfg["require_private_lobby"] is True, "config_defaults.require_private_lobby must be true")
    require(cfg["respect_no_mods_tag"] is True, "config_defaults.respect_no_mods_tag must be true")
    require(cfg["allow_degraded_fallback"] is False, "config_defaults.allow_degraded_fallback must be false")
    require(cfg["allow_lan_without_session"] is False, "config_defaults.allow_lan_without_session must be false")
    require(cfg["decoy_multiplier"] is None, "config_defaults.decoy_multiplier must be nil")
    lua.execute(
        f"local M = dofile({math_path!r}); "
        f"local c, w = M.validate_and_normalize_config(dofile({cfg_path!r}), M.DEFAULT_CONFIG); "
        f"assert(#w == 0, 'config_defaults warnings: ' .. table.concat(w, '; '))"
    )
except Exception as exc:  # noqa: BLE001
    raise RuntimeError(f"Shipped config validation failed: {exc}") from exc
print("CONFIG OK")

# ---------------------------------------------------------------------------
# 2b. CROSS-FILE CONTRACT #1: version consistency across artifacts (AUDIT-33).
#     ONE release-version contract; every copy below is MANDATORY. A missing
#     marker is a hard error (the old check silently passed when the build.bat
#     marker was absent).
# ---------------------------------------------------------------------------
version_problems: list[str] = []

# AUDIT-21: ONE normalization contract shared with the installer and
# native/build.bat: read the bytes, strip a leading UTF-8 BOM, decode UTF-8,
# normalize CRLF / lone CR to LF, encode UTF-8 WITHOUT a BOM and hash that.
def normalized_text_sha256(path: Path) -> str:
    data = path.read_bytes()
    if data.startswith(b"\xef\xbb\xbf"):
        data = data[3:]
    text = data.decode("utf-8", errors="replace").replace("\r\n", "\n").replace("\r", "\n")
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def read_dll_embedded_marker(marker: str, dll_path: Optional[Path] = None) -> Optional[str]:
    """Returns the exact ASCII value after '<marker>=' in the DLL, or None."""
    path = dll_path or (MOD_ROOT / "bin" / "SizeScoreHook.dll")
    if not path.is_file():
        return None
    match = re.search(re.escape(marker.encode("ascii")) + rb"=([0-9A-Za-z_.\-]+)", path.read_bytes())
    return None if match is None else match.group(1).decode("ascii", errors="replace")


def read_size_math_version() -> Optional[str]:
    try:
        value = lua.eval(f"dofile({math_path!r}).VERSION")
    except Exception:  # noqa: BLE001
        return None
    return None if value is None else str(value)


def read_thunderstore_version() -> Optional[str]:
    toml_path = ROOT / "thunderstore.toml"
    if not toml_path.is_file():
        return None
    text = toml_path.read_text(encoding="utf-8", errors="replace")
    match = re.search(r'^\s*versionNumber\s*=\s*"([^"]+)"', text, re.MULTILINE)
    return match.group(1) if match else None


def read_build_script_version() -> Optional[str]:
    bat_path = ROOT / "native" / "build.bat"
    if not bat_path.is_file():
        return None
    text = bat_path.read_text(encoding="utf-8", errors="replace")
    match = re.search(r'SIZESCORE_MOD_VERSION\s*=\s*"?([0-9][0-9A-Za-z.\-]*)"?', text)
    return match.group(1) if match else None


def read_dll_version_marker() -> Optional[str]:
    return read_dll_embedded_marker("SIZESCORE_MOD_VERSION")


def version_define_flag() -> str:
    """C++ /D flag that feeds the single release version into a test harness.

    The native harnesses assert that stats.txt carries the production version, so
    they must not hardcode it; run_tests.py passes the value read from
    native/build.bat instead. Falling back to EXPECTED_VERSION keeps the flag
    well-formed, and the version gate above fails the run if they disagree.
    """
    version = read_build_script_version() or EXPECTED_VERSION
    return f'/DSIZESCORE_MOD_VERSION=\\"{version}\\"'



def read_changelog_version() -> Optional[str]:
    """Newest release heading, e.g. '## [1.1.3] — 2026-12-12' -> '1.1.3'."""
    changelog_path = ROOT / "CHANGELOG.md"
    if not changelog_path.is_file():
        return None
    text = changelog_path.read_text(encoding="utf-8", errors="replace")
    match = re.search(r"^##\s*\[(\d+\.\d+\.\d+)\]", text, re.MULTILINE)
    return match.group(1) if match else None


def evaluate_version_contract(values: dict[str, Optional[str]], expected: str) -> list[str]:
    """Returns a list of problems; empty means every mandatory copy agrees."""
    problems: list[str] = []
    for name, value in values.items():
        if value is None:
            problems.append(f"{name} is MISSING (mandatory marker)")
        elif value != expected:
            problems.append(f"{name}={value!r}, expected {expected!r}")
    return problems


# AUDIT-33 self-test: a simulated consistent bump passes, a missing marker or a
# mismatch stops the gate. This runs against synthetic values, so it proves the
# gate logic independently of the repository state.
_SIM_NAMES = [
    "thunderstore.toml versionNumber",
    "size_math.lua M.VERSION",
    "native/build.bat SIZESCORE_MOD_VERSION",
    "DLL SIZESCORE_MOD_VERSION marker",
    "CHANGELOG.md newest release heading",
    "tests EXPECTED_VERSION",
]
simulated_bump = {name: "9.9.9" for name in _SIM_NAMES}
require(
    not evaluate_version_contract(simulated_bump, "9.9.9"),
    "VERSION GATE SELF-TEST: a consistent simulated bump must pass",
)
for broken_name in _SIM_NAMES:
    missing_case = dict(simulated_bump)
    missing_case[broken_name] = None
    mismatch_case = dict(simulated_bump)
    mismatch_case[broken_name] = "9.9.8"
    for label, case in (("missing", missing_case), ("mismatch", mismatch_case)):
        problems = evaluate_version_contract(case, "9.9.9")
        require(
            len(problems) == 1 and broken_name in problems[0],
            f"VERSION GATE SELF-TEST: {label} {broken_name} must stop the gate (got {problems!r})",
        )
print(f"VERSION GATE SELF-TEST OK ({len(_SIM_NAMES)} mandatory copies; missing/mismatch rejected)")

size_math_version = read_size_math_version()
toml_version = read_thunderstore_version()
build_version = read_build_script_version()
dll_version = read_dll_version_marker()
changelog_version = read_changelog_version()
version_problems = evaluate_version_contract(
    {
        "size_math.lua M.VERSION": size_math_version,
        "thunderstore.toml versionNumber": toml_version,
        "native/build.bat SIZESCORE_MOD_VERSION": build_version,
        "DLL SIZESCORE_MOD_VERSION marker": dll_version,
        "CHANGELOG.md newest release heading": changelog_version,
        "tests EXPECTED_VERSION": EXPECTED_VERSION,
    },
    EXPECTED_VERSION,
)
if version_problems:
    raise RuntimeError(
        "Version consistency check failed (AUDIT-33: every copy is mandatory; "
        "bump/release them together and rebuild the DLL): " + "; ".join(version_problems)
    )
print(
    "VERSION CONSISTENCY OK ("
    + EXPECTED_VERSION
    + "; size_math.lua, thunderstore.toml, native/build.bat, DLL-embedded marker, CHANGELOG heading, tests)"
)

# ---------------------------------------------------------------------------
# 3. Pure Lua math, parser, config validation, checksum, and policy unit tests
# ---------------------------------------------------------------------------
test_path = str(ROOT / "tests" / "test_size_math.lua").replace("\\", "/")
lua.globals().SIZESCORE_TEST_GOLDEN_PAYLOAD_PATH = str(GOLDEN_PAYLOAD_PATH)
lua.execute(f"dofile({test_path!r})")
math_golden_seen = lua.globals().SIZESCORE_TEST_FNV_GOLDEN
print(f"LUA UNIT GOLDEN CHECKSUM: {math_golden_seen} (expected {GOLDEN_CONFIG_CHECKSUM})")
require(
    str(math_golden_seen) == GOLDEN_CONFIG_CHECKSUM,
    f"Lua canonical checksum golden mismatch: {math_golden_seen!r} != {GOLDEN_CONFIG_CHECKSUM!r}",
)
print("LUA UNIT TESTS PASSED (golden vectors)")
# Re-run the Lua math suite in a child process to parse its check counter. This
# makes a missing/mangled summary line a hard error (AUDIT_v3 HIGH-9).
math_child_code = (
    "from lupa import LuaRuntime; "
    "rt = LuaRuntime(); "
    f"rt.globals().SIZESCORE_TEST_GOLDEN_PAYLOAD_PATH = {str(GOLDEN_PAYLOAD_PATH)!r}; "
    f"rt.execute(\"dofile('{test_path}')\")"
)
math_run = run_proc(
    [sys.executable, "-c", math_child_code],
    timeout=TEST_TIMEOUT,
    what="test_size_math.lua",
)
print(math_run.stdout.strip())
if math_run.returncode != 0:
    print(math_run.stderr, file=sys.stderr)
    raise RuntimeError(f"test_size_math.lua failed (exit {math_run.returncode})")
m_math = re.search(r"SizeMath checks=(\d+) failures=(\d+)", math_run.stdout)
require(m_math is not None, "SizeMath summary line 'checks=... failures=...' is missing")
require(int(m_math.group(2)) == 0, f"SizeMath reported failures={m_math.group(2)}")
require(
    int(m_math.group(1)) == SIZE_MATH_CHECKS_EXPECTED,
    f"SizeMath check count changed: {m_math.group(1)} != expected {SIZE_MATH_CHECKS_EXPECTED}",
)
print(f"LUA UNIT CHECK COUNT OK ({m_math.group(1)} == {SIZE_MATH_CHECKS_EXPECTED})")

# ---------------------------------------------------------------------------
# 4. main.lua integration tests: isolated per-environment Mod-tree copies.
#    Run in a child Python process so Windows unloads any DLL loaded via
#    package.loadlib before TemporaryDirectory cleanup.
# ---------------------------------------------------------------------------
with tempfile.TemporaryDirectory(prefix="sizescore_main_int_") as tmp_int:
    tmp_root = Path(tmp_int)
    tmp_mod = tmp_root / "Template" / "SizeScoreMod"
    shutil.copytree(MOD_ROOT, tmp_mod, ignore=shutil.ignore_patterns("runtime"))
    (tmp_mod / "runtime").mkdir(exist_ok=True)

    env_roots: list[Path] = []
    for index in range(INTEGRATION_ENV_COUNT):
        dst = tmp_root / f"env{index:02d}" / "SizeScoreMod"
        shutil.copytree(MOD_ROOT, dst, ignore=shutil.ignore_patterns("runtime"))
        (dst / "runtime").mkdir()
        env_roots.append(dst)

    int_test_path = str(ROOT / "tests" / "test_main_integration.lua").replace("\\", "/")
    roots_lua = (
        "{"
        + ",".join('"%s"' % str(p).replace("\\", "/").replace('"', '\\"') for p in env_roots)
        + "}"
    )
    child_code = (
        "from lupa import LuaRuntime; "
        "rt = LuaRuntime(); "
        f"rt.globals()._TEST_MOD_ROOT = {str(tmp_mod)!r}; "
        f"rt.globals()._TEST_SCRIPT = {int_test_path!r}; "
        f"rt.execute('_TEST_ENV_ROOTS = {roots_lua}'); "
        "rt.execute('dofile(_TEST_SCRIPT)')"
    )
    res_int = run_proc(
        [sys.executable, "-c", child_code],
        timeout=TEST_TIMEOUT,
        what="test_main_integration.lua",
    )
    if res_int.stdout.strip():
        print(res_int.stdout.strip())
    if res_int.returncode != 0:
        print(res_int.stderr, file=sys.stderr)
        raise RuntimeError(f"test_main_integration.lua failed (exit {res_int.returncode})")
    m_int = re.search(r"MainIntegration checks=(\d+) failures=(\d+)", res_int.stdout)
    # AUDIT_v3 HIGH-9: a missing summary line is a HARD ERROR, never a silent pass.
    require(m_int is not None, "MainIntegration summary line 'checks=... failures=...' is missing")
    require(int(m_int.group(2)) == 0, f"MainIntegration reported failures={m_int.group(2)}")
    require(
        int(m_int.group(1)) == MAIN_INTEGRATION_CHECKS_EXPECTED,
        f"MainIntegration check count changed: {m_int.group(1)} != expected {MAIN_INTEGRATION_CHECKS_EXPECTED}",
    )
    print(f"LUA INTEGRATION CHECK COUNT OK ({m_int.group(1)} == {MAIN_INTEGRATION_CHECKS_EXPECTED})")


def find_vcvars64() -> Optional[Path]:
    if shutil.which("cl.exe") and shutil.which("rc.exe"):
        return None  # already in environment
    vswhere = Path(os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)")) / (
        r"Microsoft Visual Studio\Installer\vswhere.exe"
    )
    if vswhere.is_file():
        res = run_proc(
            [
                str(vswhere),
                "-latest",
                "-products",
                "*",
                "-requires",
                "Microsoft.VisualStudio.Component.VC.Tools.x86.x64",
                "-property",
                "installationPath",
            ],
            timeout=DEFAULT_TIMEOUT,
            what="vswhere",
        )
        inst = res.stdout.strip().splitlines()
        if inst:
            cand = Path(inst[0]) / "VC" / "Auxiliary" / "Build" / "vcvars64.bat"
            if cand.is_file():
                return cand
    for prog_env in ("ProgramFiles", "ProgramFiles(x86)"):
        base = os.environ.get(prog_env)
        if not base:
            continue
        for ver in ("18", "2026", "2022", "2019"):
            for ed in ("Community", "Professional", "Enterprise", "BuildTools"):
                cand = Path(base) / "Microsoft Visual Studio" / ver / ed / "VC" / "Auxiliary" / "Build" / "vcvars64.bat"
                if cand.is_file():
                    return cand
    return None


def read_pe64_exports(pe_path: Path) -> set[str]:
    data = pe_path.read_bytes()
    require(data[:2] == b"MZ", f"Invalid PE signature: {pe_path}")
    e_lfanew = struct.unpack_from("<I", data, 0x3C)[0]
    require(data[e_lfanew : e_lfanew + 4] == b"PE\x00\x00", f"Invalid PE header: {pe_path}")
    coff_off = e_lfanew + 4
    num_sec = struct.unpack_from("<H", data, coff_off + 2)[0]
    opt_size = struct.unpack_from("<H", data, coff_off + 16)[0]
    opt_off = coff_off + 20
    magic = struct.unpack_from("<H", data, opt_off)[0]
    require(magic == 0x20B, f"Expected PE32+ (64-bit) image: {pe_path}")
    exp_rva, exp_size = struct.unpack_from("<II", data, opt_off + 112)
    require(exp_rva != 0 and exp_size != 0, f"No export directory: {pe_path}")

    sec_off = opt_off + opt_size
    sections = []
    for i in range(num_sec):
        s_off = sec_off + i * 40
        v_size, v_addr, r_size, r_ptr = struct.unpack_from("<IIII", data, s_off + 8)
        sections.append((v_addr, max(v_size, r_size), r_ptr))

    def rva_to_off(rva: int) -> int:
        for v_addr, span, r_ptr in sections:
            if v_addr <= rva < v_addr + span:
                return rva - v_addr + r_ptr
        raise ValueError(f"RVA {hex(rva)} outside PE sections")

    exp_off = rva_to_off(exp_rva)
    num_names = struct.unpack_from("<I", data, exp_off + 24)[0]
    names_rva = struct.unpack_from("<I", data, exp_off + 32)[0]
    names_off = rva_to_off(names_rva)
    exports: set[str] = set()
    for i in range(num_names):
        str_rva = struct.unpack_from("<I", data, names_off + i * 4)[0]
        str_off = rva_to_off(str_rva)
        end = data.index(b"\x00", str_off)
        exports.add(data[str_off:end].decode("ascii", errors="replace"))
    return exports


def read_pe64_import_dlls(pe_path: Path) -> set[str]:
    """Returns the lower-cased DLL names in the PE import directory (AUDIT-32)."""
    data = pe_path.read_bytes()
    require(data[:2] == b"MZ", f"Invalid PE signature: {pe_path}")
    e_lfanew = struct.unpack_from("<I", data, 0x3C)[0]
    require(data[e_lfanew : e_lfanew + 4] == b"PE\x00\x00", f"Invalid PE header: {pe_path}")
    coff_off = e_lfanew + 4
    num_sec = struct.unpack_from("<H", data, coff_off + 2)[0]
    opt_size = struct.unpack_from("<H", data, coff_off + 16)[0]
    opt_off = coff_off + 20
    magic = struct.unpack_from("<H", data, opt_off)[0]
    require(magic == 0x20B, f"Expected PE32+ (64-bit) image: {pe_path}")
    imp_rva, imp_size = struct.unpack_from("<II", data, opt_off + 120)
    if imp_rva == 0 or imp_size == 0:
        return set()

    sec_off = opt_off + opt_size
    sections = []
    for i in range(num_sec):
        s_off = sec_off + i * 40
        v_size, v_addr, r_size, r_ptr = struct.unpack_from("<IIII", data, s_off + 8)
        sections.append((v_addr, max(v_size, r_size), r_ptr))

    def rva_to_off(rva: int) -> int:
        for v_addr, span, r_ptr in sections:
            if v_addr <= rva < v_addr + span:
                return rva - v_addr + r_ptr
        raise ValueError(f"RVA {hex(rva)} outside PE sections")

    names: set[str] = set()
    off = rva_to_off(imp_rva)
    while off + 20 <= len(data):
        descriptor = data[off : off + 20]
        if descriptor == b"\x00" * 20:
            break
        name_rva = struct.unpack_from("<I", descriptor, 12)[0]
        if name_rva:
            name_off = rva_to_off(name_rva)
            end = data.index(b"\x00", name_off)
            names.add(data[name_off:end].decode("ascii", errors="replace").lower())
        off += 20
    return names


def read_pe_file_version(path: Path) -> Optional[str]:
    """Reads VS_FIXEDFILEINFO FileVersion exactly like the installer/native hook."""
    escaped = str(path).replace("'", "''")
    command = (
        f"$v = (Get-Item -LiteralPath '{escaped}' -ErrorAction Stop).VersionInfo; "
        "'{0}.{1}.{2}.{3}' -f $v.FileMajorPart, $v.FileMinorPart, $v.FileBuildPart, $v.FilePrivatePart"
    )
    try:
        res = ps_call(command, what="UE4SS FileVersion")
    except RuntimeError:
        return None
    if res.returncode != 0:
        return None
    lines = [line.strip() for line in res.stdout.splitlines() if line.strip()]
    return lines[-1] if lines else None


# AUDIT-32: the real-UE4SS gate must check version + runtime ABI, not only names.
SUPPORTED_UE4SS_VERSIONS = ("4.0.0.0",)
DEBUG_CRT_IMPORTS = ("msvcp140d.dll", "vcruntime140d.dll", "vcruntime140_1d.dll", "ucrtbased.dll")
REQUIRED_UE4SS_EXPORTS = [
    "?RegisterProcessLocalScriptFunctionPreCallback@Hook@Unreal@RC@@YAXV?$function@$$A6AXPEAVUObject@Unreal@RC@@AEAUFFrame@23@PEAX@Z@std@@@Z",
    "?IsInGameThread@Unreal@RC@@YA_NXZ",
    "??0FName@Unreal@RC@@QEAA@PEB_WW4EFindName@12@PEAX@Z",
    "?FindProperty@UStruct@Unreal@RC@@QEAAPEAVFProperty@23@VFName@23@@Z",
    "?GetOffset_Internal@FProperty@Unreal@RC@@QEBAAEBHXZ",
]


def evaluate_ue4ss_gate(ue4ss_dll: Path) -> list[str]:
    """Offline UE4SS.dll gate: exports + FileVersion + release-CRT imports.

    Returns concrete problems; an empty list only means the OFFLINE checks
    passed (the DLL can still be refused at runtime, e.g. by registration).
    """
    problems: list[str] = []
    try:
        exports = read_pe64_exports(ue4ss_dll)
    except Exception as exc:  # noqa: BLE001 - any parse failure is a gate failure
        return [f"{ue4ss_dll}: not a readable PE64 export image ({exc})"]
    missing = [sym for sym in REQUIRED_UE4SS_EXPORTS if sym not in exports]
    if missing:
        problems.append(f"missing expected UE4SS exports: {missing}")
    version = read_pe_file_version(ue4ss_dll)
    if not version:
        problems.append("UE4SS FileVersion could not be read (VS_FIXEDFILEINFO missing)")
    elif version not in SUPPORTED_UE4SS_VERSIONS:
        problems.append(
            f"unsupported UE4SS FileVersion {version} (supported: {', '.join(SUPPORTED_UE4SS_VERSIONS)})"
        )
    try:
        imports = read_pe64_import_dlls(ue4ss_dll)
    except Exception as exc:  # noqa: BLE001
        problems.append(f"UE4SS import table could not be read ({exc})")
        imports = set()
    debug_imports = sorted(name for name in imports if name in DEBUG_CRT_IMPORTS)
    if debug_imports:
        problems.append(
            "UE4SS links the debug CRT (" + ", ".join(debug_imports) + "); a debug build is unsupported for a shipping loader"
        )
    return problems


def build_with_msvc(bat_lines: list[str], cwd: Path) -> SimpleNamespace:
    vcvars = find_vcvars64()
    bat_path = cwd / "build_cmd.bat"
    prefix = ["@echo off"]
    if vcvars:
        prefix.append(f'call "{vcvars}" >nul')
        prefix.append("if errorlevel 1 exit /b 1")
    elif not (shutil.which("cl.exe") and shutil.which("rc.exe")):
        raise RuntimeError(
            "No MSVC cl.exe / rc.exe / vcvars64.bat found. This test suite requires "
            "Visual Studio Build Tools with 'Desktop development with C++' (README.md)."
        )
    bat_path.write_text("\n".join(prefix + bat_lines) + "\n", encoding="utf-8")
    comp = run_proc(["cmd", "/c", str(bat_path)], timeout=BUILD_TIMEOUT, cwd=cwd, what="MSVC build")
    if comp.returncode != 0:
        print(comp.stdout)
        print(comp.stderr, file=sys.stderr)
        raise RuntimeError(f"MSVC build failed (exit {comp.returncode})")
    return comp


def make_fake_ue4ss_dll(dest: Path, version: str = "4.0.0.0") -> Path:
    """Builds a minimal PE DLL carrying the requested FILEVERSION (test fixture)."""
    dest = dest.resolve()
    dest.parent.mkdir(parents=True, exist_ok=True)
    tag = hashlib.sha1(str(dest).encode("utf-8", errors="replace")).hexdigest()[:8]
    work = dest.parent / (f".fake_ue4ss_{tag}_{version.replace('.', '_')}")
    if work.exists():
        shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True)
    try:
        comma = version.replace(".", ",")
        rc_path = work / "ue4ss_ver.rc"
        rc_path.write_text(
            "1 VERSIONINFO\n"
            f"FILEVERSION {comma}\n"
            f"PRODUCTVERSION {comma}\n"
            "BEGIN\n"
            '  BLOCK "StringFileInfo"\n'
            "  BEGIN\n"
            '    BLOCK "040904b0"\n'
            "    BEGIN\n"
            f'      VALUE "FileVersion", "{version}"\n'
            "    END\n"
            "  END\n"
            '  BLOCK "VarFileInfo"\n'
            "  BEGIN\n"
            '    VALUE "Translation", 0x409, 1200\n'
            "  END\n"
            "END\n",
            encoding="ascii",
        )
        cpp_path = work / "fake_ue4ss.cpp"
        cpp_path.write_text(
            'extern "C" __declspec(dllexport) int SizeScoreFakeUe4ss(void) { return 0; }\n',
            encoding="ascii",
        )
        res_path = work / "ue4ss_ver.res"
        build_with_msvc(
            [
                f'rc.exe /nologo /fo "{res_path}" "{rc_path}"',
                f'cl.exe /nologo /O2 /W4 /MD /LD /EHsc "{cpp_path}" "{res_path}" /Fe:"{dest}"',
            ],
            work,
        )
    finally:
        shutil.rmtree(work, ignore_errors=True)
    require(dest.is_file(), f"Fake UE4SS.dll was not created at {dest}")
    return dest


def make_minimal_pe_bytes() -> bytes:
    """Minimal MZ + PE32+ header stub: enough for the AUDIT-22 format check."""
    dos = bytearray(64)
    dos[0:2] = b"MZ"
    struct.pack_into("<I", dos, 0x3C, 0x40)  # e_lfanew -> PE header
    coff = struct.pack("<HHIIIHH", 0x8664, 0, 0, 0, 0, 0, 0)  # x64 COFF
    opt = bytearray(0x70)
    struct.pack_into("<H", opt, 0, 0x20B)  # PE32+ magic
    return bytes(dos) + b"PE\x00\x00" + coff + bytes(opt) + b"\x00" * 16


def make_fake_game(
    root: Path,
    *,
    ue4ss_version: Optional[str] = "4.0.0.0",
    with_dll: bool = True,
    with_proxy: bool = True,
    with_mods: bool = True,
    with_game_exe: bool = True,
    proxy_is_pe: bool = True,
) -> Path:
    """Creates a fake MECCHA CHAMELEON/UE4SS layout for installer scenarios."""
    game = root / "FakeGame"
    win64 = game / "Chameleon" / "Binaries" / "Win64"
    ue4ss_dir = win64 / "ue4ss"
    mods_dir = ue4ss_dir / "Mods"
    if with_mods:
        mods_dir.mkdir(parents=True, exist_ok=True)
    else:
        ue4ss_dir.mkdir(parents=True, exist_ok=True)
    if with_dll and ue4ss_version:
        make_fake_ue4ss_dll(ue4ss_dir / "UE4SS.dll", ue4ss_version)
    if with_game_exe:
        (win64 / "PenguinHotel-Win64-Shipping.exe").write_bytes(make_minimal_pe_bytes())
    if with_proxy:
        proxy_path = win64 / "dwmapi.dll"
        if proxy_is_pe:
            proxy_path.write_bytes(make_minimal_pe_bytes())
        else:
            proxy_path.write_text("this is not a PE loader proxy\n", encoding="utf-8")
    return game


def resolve_game_dir() -> Optional[Path]:
    """LOW-17(c): UE4SS discovery is ONLY via SIZESCORE_GAME_DIR / --game-dir.

    No hardcoded Steam/dev paths: a foreign or stale UE4SS.dll must never turn a
    healthy machine red (nor create false confidence).
    """
    candidate = ARGS.game_dir or os.environ.get("SIZESCORE_GAME_DIR")
    if not candidate:
        return None
    path = Path(candidate)
    return path if path.is_dir() else None


def find_real_ue4ss(game_dir: Path) -> Optional[Path]:
    candidate = game_dir / "Chameleon" / "Binaries" / "Win64" / "ue4ss" / "UE4SS.dll"
    return candidate if candidate.is_file() else None


# ---------------------------------------------------------------------------
# 5. Native C++ DLL hook, UB boundary, FProperty, IPC error, and concurrency tests
# ---------------------------------------------------------------------------
dll_src = MOD_ROOT / "bin" / "SizeScoreHook.dll"
manifest_src = MOD_ROOT / "bin" / "SizeScoreHook.sha256"
require(dll_src.is_file(), f"Missing built DLL at {dll_src}")
require(manifest_src.is_file(), f"Missing DLL manifest at {manifest_src}")

with tempfile.TemporaryDirectory(prefix="sizescore_native_test_") as tmp:
    tmp_path = Path(tmp)
    (tmp_path / "bin").mkdir()
    (tmp_path / "runtime").mkdir()
    shutil.copy2(dll_src, tmp_path / "bin" / "SizeScoreHook.dll")

    exe_path = tmp_path / "test_native_hook.exe"
    cpp_path = ROOT / "tests" / "test_native_hook.cpp"
    build_with_msvc([f'cl.exe /nologo /O2 /W4 /MD /EHsc {version_define_flag()} "{cpp_path}" /Fe:"{exe_path}"'], tmp_path)

    run = run_proc(
        [str(exe_path), str(tmp_path), str(GOLDEN_PAYLOAD_PATH)],
        timeout=TEST_TIMEOUT,
        what="test_native_hook.exe",
    )
    print(run.stdout.strip())
    # LOW-17(a): the L2 comma-locale test is an environment-dependent OPTIONAL
    # gate; its machine-readable marker folds it into OPTIONAL_GATE_SKIPS.
    if "SKIP: native L2 comma-locale test" in run.stdout:
        OPTIONAL_GATE_SKIPS.append("native L2 comma-locale test (German_Germany.1252 locale unavailable)")
    if run.returncode != 0:
        print(run.stderr, file=sys.stderr)
        raise RuntimeError(f"test_native_hook.exe failed (exit {run.returncode})")
    # HIGH-8: the binary now prints its REAL runtime scenario count; require an
    # exact match with the expected count (a shrinking suite is a hard failure).
    m_native = re.search(
        r"Native hook C\+\+ checks PASSED \((\d+) in-process scenarios \+ production DLL ABI checks\)",
        run.stdout,
    )
    require(m_native is not None, "test_native_hook.exe did not report its real scenario count")
    native_scenarios = int(m_native.group(1))
    require(
        native_scenarios == NATIVE_SCENARIOS_EXPECTED,
        f"Native C++ scenario count changed: {native_scenarios} != {NATIVE_SCENARIOS_EXPECTED}",
    )
    print(f"NATIVE SCENARIO COUNT OK ({native_scenarios} == {NATIVE_SCENARIOS_EXPECTED})")

    # -----------------------------------------------------------------------
    # 6. Mock UE4SS.dll registration, version allowlist, prefix-rejection, SEH,
    #    and FindProperty tests. MED-23: the mock-mode SET is exact.
    # -----------------------------------------------------------------------
    reg_exe = tmp_path / "test_ue4ss_registration.exe"
    reg_cpp = ROOT / "tests" / "test_ue4ss_registration.cpp"
    mock_cpp = ROOT / "tests" / "mock_ue4ss.cpp"
    build_with_msvc([f'cl.exe /nologo /O2 /W4 /MD /EHsc {version_define_flag()} "{reg_cpp}" /Fe:"{reg_exe}"'], tmp_path)

    mock_cases = [
        (1, "4,0,0,0", "4.0.0.0"),
        (2, "5,0,0,0", "5.0.0.0"),
        (3, "4,0,0,0", "4.0.0.0"),
        (4, "4,0,0,0", "4.0.0.0"),
        # Mode 5: UE4SS.dll without the IsInGameThread export (AUDIT_v2 M7); the
        # native hook must refuse to register instead of silently dropping the guard.
        (5, "4,0,0,0", "4.0.0.0"),
    ]
    require(
        {mode for mode, _, _ in mock_cases} == UE4SS_MOCK_MODES_EXPECTED,
        f"UE4SS registration mock-mode set changed: {sorted({m for m, _, _ in mock_cases})}",
    )
    for mode, fv_comma, fv_dot in mock_cases:
        case_dir = tmp_path / f"ue4ss_mode_{mode}"
        (case_dir / "mod" / "bin").mkdir(parents=True)
        (case_dir / "mod" / "runtime").mkdir(parents=True)
        shutil.copy2(dll_src, case_dir / "mod" / "bin" / "SizeScoreHook.dll")

        rc_path = case_dir / "ue4ss_ver.rc"
        res_path = case_dir / "ue4ss_ver.res"
        ue4ss_dll = case_dir / "UE4SS.dll"
        rc_path.write_text(
            f'1 VERSIONINFO\n'
            f'FILEVERSION {fv_comma}\n'
            f'PRODUCTVERSION {fv_comma}\n'
            f'BEGIN\n'
            f'  BLOCK "StringFileInfo"\n'
            f'  BEGIN\n'
            f'    BLOCK "040904b0"\n'
            f'    BEGIN\n'
            f'      VALUE "FileVersion", "{fv_dot}"\n'
            f'    END\n'
            f'  END\n'
            f'  BLOCK "VarFileInfo"\n'
            f'  BEGIN\n'
            f'    VALUE "Translation", 0x409, 1200\n'
            f'  END\n'
            f'END\n',
            encoding="ascii",
        )
        build_with_msvc(
            [
                f'rc.exe /nologo /fo "{res_path}" "{rc_path}"',
                f'cl.exe /nologo /O2 /W4 /MD /LD /EHsc /DMOCK_MODE={mode} "{mock_cpp}" "{res_path}" /Fe:"{ue4ss_dll}"',
            ],
            case_dir,
        )
        res = run_proc(
            [str(reg_exe), str(mode), str(ue4ss_dll), str(case_dir / "mod")],
            timeout=TEST_TIMEOUT,
            what=f"test_ue4ss_registration mode {mode}",
        )
        if res.returncode != 0:
            print(res.stdout)
            print(res.stderr, file=sys.stderr)
            raise RuntimeError(f"test_ue4ss_registration mode {mode} failed (exit {res.returncode})")
    print(f"UE4SS registration C++ checks PASSED ({len(mock_cases)} modes; exact set {sorted(UE4SS_MOCK_MODES_EXPECTED)})")

    # -----------------------------------------------------------------------
    # 7. UE4SS gate (AUDIT-32): exports + FileVersion + debug-CRT imports.
    #    7a. Mock-DLL self-tests ALWAYS run (no game dir required):
    #        right exports + version/CRT combination -> pass or concrete reject.
    #    7b. A configured game dir makes the real-UE4SS gate MANDATORY.
    #    The gate is strictly OFFLINE: actual in-game registration is NOT tested.
    # -----------------------------------------------------------------------
    gate_root = tmp_path / "ue4ss_gate"
    gate_ok_dll = tmp_path / "ue4ss_mode_1" / "UE4SS.dll"  # mode-1 mock: right exports, v4.0.0.0, /MD
    gate_bad_version_dll = gate_root / "bad_version" / "UE4SS.dll"
    gate_debug_crt_dll = gate_root / "debug_crt" / "UE4SS.dll"

    def build_gate_mock(dest: Path, fv_comma: str, fv_dot: str, debug_crt: bool) -> None:
        work = dest.parent
        work.mkdir(parents=True, exist_ok=True)
        rc_path = work / "gate_ver.rc"
        res_path = work / "gate_ver.res"
        rc_path.write_text(
            f'1 VERSIONINFO\n'
            f'FILEVERSION {fv_comma}\n'
            f'PRODUCTVERSION {fv_comma}\n'
            f'BEGIN\n'
            f'  BLOCK "StringFileInfo"\n'
            f'  BEGIN\n'
            f'    BLOCK "040904b0"\n'
            f'    BEGIN\n'
            f'      VALUE "FileVersion", "{fv_dot}"\n'
            f'    END\n'
            f'  END\n'
            f'  BLOCK "VarFileInfo"\n'
            f'  BEGIN\n'
            f'    VALUE "Translation", 0x409, 1200\n'
            f'  END\n'
            f'END\n',
            encoding="ascii",
        )
        crt_flag = "/MDd" if debug_crt else "/MD"
        build_with_msvc(
            [
                f'rc.exe /nologo /fo "{res_path}" "{rc_path}"',
                f'cl.exe /nologo /O2 /W4 {crt_flag} /LD /EHsc /DMOCK_MODE=1 "{mock_cpp}" "{res_path}" /Fe:"{dest}"',
            ],
            work,
        )

    require(gate_ok_dll.is_file(), "UE4SS gate self-test: mode-1 mock DLL is missing")
    build_gate_mock(gate_bad_version_dll, "5,0,0,0", "5.0.0.0", debug_crt=False)
    build_gate_mock(gate_debug_crt_dll, "4,0,0,0", "4.0.0.0", debug_crt=True)

    gate_ok_problems = evaluate_ue4ss_gate(gate_ok_dll)
    require(
        not gate_ok_problems,
        f"UE4SS GATE SELF-TEST: a mock DLL with the right exports, supported FileVersion and release CRT must pass (got {gate_ok_problems})",
    )
    gate_version_problems = evaluate_ue4ss_gate(gate_bad_version_dll)
    require(
        any("FileVersion" in problem and "5.0.0.0" in problem for problem in gate_version_problems),
        f"UE4SS GATE SELF-TEST: unsupported FileVersion must be rejected with a concrete reason (got {gate_version_problems})",
    )
    gate_crt_problems = evaluate_ue4ss_gate(gate_debug_crt_dll)
    require(
        any("debug CRT" in problem and any(name in problem.lower() for name in DEBUG_CRT_IMPORTS) for problem in gate_crt_problems),
        f"UE4SS GATE SELF-TEST: debug-CRT imports must be rejected with a concrete reason (got {gate_crt_problems})",
    )
    print(
        "UE4SS GATE SELF-TEST OK (right exports + v4.0.0.0 + release CRT passes; "
        "unsupported FileVersion and debug-CRT DLLs are rejected with reasons)"
    )

    configured_game_dir = resolve_game_dir()
    if configured_game_dir is None:
        skip_reason = (
            "game directory not configured; set SIZSCORE_GAME_DIR or pass --game-dir to "
            "enable the real UE4SS.dll export/version/CRT check"
        )
        skip_reason = skip_reason.replace("SIZSCORE_GAME_DIR", "SIZESCORE_GAME_DIR")
        print(f"SKIP: {skip_reason}")
        OPTIONAL_GATE_SKIPS.append(skip_reason)
    else:
        real_ue4ss = find_real_ue4ss(configured_game_dir)
        if real_ue4ss is None:
            reason = (
                f"game dir {configured_game_dir} is configured but "
                "Chameleon/Binaries/Win64/ue4ss/UE4SS.dll is missing"
            )
            print(f"FATAL GATE SKIP: {reason}")
            FATAL_GATE_SKIPS.append(reason)
        else:
            real_gate_problems = evaluate_ue4ss_gate(real_ue4ss)
            if real_gate_problems:
                reason = f"real UE4SS.dll at {real_ue4ss} was rejected: " + "; ".join(real_gate_problems)
                print(f"FATAL GATE SKIP: {reason}")
                FATAL_GATE_SKIPS.append(reason)
            else:
                print(
                    f"REAL UE4SS.dll OFFLINE GATE OK ({real_ue4ss}): expected exports, "
                    f"FileVersion in {SUPPORTED_UE4SS_VERSIONS}, release CRT (no debug imports)."
                )
            print(
                "NOTE: the real-UE4SS gate only verifies the PE export table, VS_FIXEDFILEINFO "
                "FileVersion and release/debug CRT imports OFFLINE. Actual in-game registration and "
                "loading of UE4SS/the hook were NOT tested by this suite."
            )

    # -----------------------------------------------------------------------
    # 8. DLL freshness & artifact gate (AUDIT_v3 CRIT-2 + PROJECT_AUDIT 21).
    #    (a) DLL bytes              vs manifest dll_sha256
    #    (b) normalized C++ source  vs manifest source_sha256  AND the
    #        SIZSCORE_SOURCE_SHA256 fingerprint embedded in the DLL
    #    (c) normalized build.bat   vs manifest build_script_sha256 AND the
    #        SIZSCORE_BUILD_SCRIPT_SHA256 fingerprint embedded in the DLL
    #    Without --allow-stale-dll this is a HARD FAILURE; with it, exit code 3.
    # -----------------------------------------------------------------------
    build_script = ROOT / "native" / "build.bat"
    dll_source = ROOT / "native" / "SizeScoreHook.cpp"
    source_hash = normalized_text_sha256(dll_source)

    def read_manifest(path: Path) -> dict[str, str]:
        kv: dict[str, str] = {}
        if not path.is_file():
            return kv
        for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
            if "=" in line:
                key, value = line.split("=", 1)
                kv[key.strip()] = value.strip().lower()
        return kv

    def evaluate_dll_artifact(
        manifest_path: Path,
        dll_path: Path,
        source_path: Path,
        build_script_path: Path,
    ) -> list[str]:
        """AUDIT-21: all three hashes from the manifest AND both DLL markers."""
        if not dll_path.is_file():
            return [f"missing DLL: {dll_path}"]
        manifest_kv = read_manifest(manifest_path)
        if not manifest_kv:
            return [f"missing/empty DLL manifest: {manifest_path}"]
        problems: list[str] = []
        expected_source_hash = normalized_text_sha256(source_path)
        expected_build_hash = normalized_text_sha256(build_script_path)
        actual_dll_hash = hashlib.sha256(dll_path.read_bytes()).hexdigest()
        if manifest_kv.get("dll_sha256") != actual_dll_hash:
            problems.append(
                f"DLL sha256 mismatch: manifest={manifest_kv.get('dll_sha256')} actual={actual_dll_hash}"
            )
        if manifest_kv.get("source_sha256") != expected_source_hash:
            problems.append(
                f"manifest source_sha256 mismatch: manifest={manifest_kv.get('source_sha256')} source={expected_source_hash}"
            )
        embedded_source = read_dll_embedded_marker("SIZESCORE_SOURCE_SHA256", dll_path)
        if embedded_source != expected_source_hash:
            problems.append(
                f"DLL-embedded SIZESCORE_SOURCE_SHA256 mismatch: dll={embedded_source} source={expected_source_hash}"
            )
        if manifest_kv.get("build_script_sha256") != expected_build_hash:
            problems.append(
                f"manifest build_script_sha256 mismatch: manifest={manifest_kv.get('build_script_sha256')} build.bat={expected_build_hash}"
            )
        embedded_build = read_dll_embedded_marker("SIZESCORE_BUILD_SCRIPT_SHA256", dll_path)
        if embedded_build != expected_build_hash:
            problems.append(
                "DLL-embedded SIZESCORE_BUILD_SCRIPT_SHA256 mismatch: "
                f"dll={embedded_build} build.bat={expected_build_hash} (the DLL was not rebuilt after build.bat changed)"
            )
        return problems

    def patch_dll_ascii_marker(data: bytearray, marker: bytes, value: str) -> None:
        index = data.find(marker)
        require(index >= 0, f"AUDIT-21 self-test: marker {marker!r} not found in the DLL")
        start = index + len(marker)
        require(
            re.fullmatch(rb"[0-9A-Za-z_.\-]+", bytes(data[start : start + len(value)])) is not None,
            f"AUDIT-21 self-test: unexpected value after {marker!r} in the DLL",
        )
        data[start : start + len(value)] = value.encode("ascii")

    # AUDIT-21 self-test: "edit build.bat and update ONLY its manifest field
    # while the DLL is unchanged" must be rejected. Fixtures live in a temp dir
    # and the embedded fingerprints are patched so the baseline is
    # self-consistent regardless of the current rebuild state.
    selftest_dir = tmp_path / "dll_freshness_selftest"
    selftest_dir.mkdir(exist_ok=True)
    selftest_dll = selftest_dir / "SizeScoreHook.dll"
    selftest_manifest = selftest_dir / "SizeScoreHook.sha256"
    selftest_cpp = selftest_dir / "SizeScoreHook.cpp"
    selftest_bat = selftest_dir / "build.bat"
    shutil.copy2(dll_source, selftest_cpp)
    shutil.copy2(build_script, selftest_bat)
    selftest_source_hash = normalized_text_sha256(selftest_cpp)
    selftest_build_hash = normalized_text_sha256(selftest_bat)
    patched_dll_bytes = bytearray(dll_src.read_bytes())
    patch_dll_ascii_marker(patched_dll_bytes, b"SIZESCORE_SOURCE_SHA256=", selftest_source_hash)
    patch_dll_ascii_marker(patched_dll_bytes, b"SIZESCORE_BUILD_SCRIPT_SHA256=", selftest_build_hash)
    selftest_dll.write_bytes(bytes(patched_dll_bytes))
    selftest_dll_hash = hashlib.sha256(bytes(patched_dll_bytes)).hexdigest()

    def write_selftest_manifest(build_script_sha256: str) -> None:
        selftest_manifest.write_text(
            f"dll_sha256={selftest_dll_hash}\n"
            f"source_sha256={selftest_source_hash}\n"
            f"build_script_sha256={build_script_sha256}\n",
            encoding="utf-8",
        )

    write_selftest_manifest(selftest_build_hash)
    require(
        not evaluate_dll_artifact(selftest_manifest, selftest_dll, selftest_cpp, selftest_bat),
        "AUDIT-21 self-test: a self-consistent DLL+manifest+source+build.bat fixture must pass",
    )
    selftest_bat.write_text(
        selftest_bat.read_text(encoding="utf-8", errors="replace")
        + "\nrem audit-21 self-test: simulated build.bat edit without rebuilding the DLL\n",
        encoding="utf-8",
    )
    edited_build_hash = normalized_text_sha256(selftest_bat)
    require(edited_build_hash != selftest_build_hash, "AUDIT-21 self-test: the simulated build.bat edit changed nothing")
    write_selftest_manifest(edited_build_hash)  # manifest-only update, DLL unchanged
    selftest_problems = evaluate_dll_artifact(selftest_manifest, selftest_dll, selftest_cpp, selftest_bat)
    require(
        any("DLL-embedded SIZESCORE_BUILD_SCRIPT_SHA256" in problem for problem in selftest_problems),
        "AUDIT-21 self-test: a build.bat edit + manifest-only update with an unchanged DLL must be rejected "
        f"(got {selftest_problems})",
    )
    print("DLL FRESHNESS GATE SELF-TEST OK (build.bat edit + manifest-only update is rejected)")

    fresh_errors = evaluate_dll_artifact(manifest_src, dll_src, dll_source, build_script)
    # Keep the runtime-reported fingerprint check too (the DLL writes its own
    # compile-time source hash into runtime\\stats.txt during the native tests).
    stats_path = tmp_path / "runtime" / "stats.txt"
    compiled_hash = None
    if stats_path.is_file():
        for line in stats_path.read_text(encoding="utf-8", errors="replace").splitlines():
            if line.startswith("source_sha256="):
                compiled_hash = line.split("=", 1)[1].strip()
                break
        if compiled_hash != source_hash:
            fresh_errors.append(
                f"DLL runtime-reported source_sha256 mismatch: dll={compiled_hash} source={source_hash}"
            )

    if not fresh_errors:
        print(f"DLL source, build-script, manifest & embedded-fingerprint gate OK ({source_hash})")
    else:
        msg = "; ".join(fresh_errors) + " (rebuild: native/build.bat)"
        if ARGS.allow_stale_dll:
            print("!" * 78)
            print("!!! --allow-stale-dll: DLL FRESHNESS GATE DOWNGRADED TO WARNING !!!")
            print("!!! The checked-in DLL is stale or inconsistent with native/SizeScoreHook.cpp !!!")
            print("!!! or native/build.bat (manifest and DLL-embedded fingerprints disagree).  !!!")
            print("!!! These test results do NOT prove a fresh build and are NOT release-grade.  !!!")
            print("!" * 78)
            print("WARNING: " + msg)
            SUMMARY_WARNINGS.append(
                "--allow-stale-dll used; the checked-in DLL is stale or inconsistent with the source/build script."
            )
            STALE_DLL_ALLOWED = True
        else:
            raise RuntimeError(
                "STALE DLL: " + msg + "\n"
                "Rebuild it with native\\build.bat, or pass --allow-stale-dll to run the rest "
                "of the suite in explicitly non-release-grade mode (exit code 3)."
            )

    # AUDIT_v3 CRIT-2: --allow-stale-dll is an explicit, non-release-grade mode
    # that terminates with exit code 3 and a clear banner. The installer suite
    # deliberately refuses a stale shipped DLL, so running it here could only
    # produce a misleading failure; stop before it.
    if STALE_DLL_ALLOWED:
        print("")
        print("!" * 78)
        print("!!! EXIT 3: --allow-stale-dll used; the checked-in DLL is stale/inconsistent. !!!")
        print("!!! The Lua/native checks above ran, but the installer integrity scenarios are !!!")
        print("!!! intentionally NOT run against a stale artifact. NOT RELEASE-GRADE.         !!!")
        print("!!! Rebuild with native\\build.bat and re-run without --allow-stale-dll.         !!!")
        print("!" * 78)
        sys.exit(3)

# ---------------------------------------------------------------------------
# 9. PowerShell installer syntax, install/upgrade, stale-DLL rejection, rollback,
#    uninstall, and CRIT-1 backup-recovery scenarios.
# ---------------------------------------------------------------------------
installer_path = ROOT / "Install-SizeScoreMod.ps1"
require(installer_path.is_file(), f"Missing installer script at {installer_path}")
ps_check = ps_call(
    "$e=$null; [System.Management.Automation.Language.Parser]::ParseFile("
    f"'{str(installer_path).replace(chr(39), chr(39) * 2)}', [ref]$null, [ref]$e) | Out-Null; "
    "if ($e.Count -gt 0) { $e; exit 1 }",
    what="installer syntax check",
)
require(ps_check.returncode == 0, f"PowerShell syntax check failed:\n{ps_check.stdout}\n{ps_check.stderr}")
print("INSTALLER SYNTAX OK")

with tempfile.TemporaryDirectory(prefix="sizescore_inst_test_") as tmp_inst:
    inst_root = Path(tmp_inst)
    scenario_count = 0

    def scenario(name: str) -> None:
        global scenario_count
        scenario_count += 1
        print(f"INSTALLER SCENARIO {scenario_count}: {name}")

    game_dir = make_fake_game(inst_root / "GameA")
    win64_dir = game_dir / "Chameleon" / "Binaries" / "Win64"
    mods_dir = win64_dir / "ue4ss" / "Mods"
    target_dir = mods_dir / "SizeScoreMod"
    backup_path = mods_dir / "SizeScoreMod.config.lua.bak"
    sibling_mod = mods_dir / "SiblingMod"
    sibling_mod.mkdir()
    (sibling_mod / "keep.txt").write_text("keep", encoding="utf-8")

    def _mutex_free_probe() -> bool:
        probe = (
            "$m = New-Object System.Threading.Mutex($false, 'Local\\SizeScoreMod.Install'); "
            "$free = $false; "
            "try { $free = $m.WaitOne(0) } "
            "catch [System.Threading.AbandonedMutexException] { $free = $true }; "
            "if ($free) { try { $m.ReleaseMutex() } catch { } }; "
            "$m.Dispose(); if ($free) { exit 0 } else { exit 1 }"
        )
        return ps_exit(probe) == 0

    def _installer_process_diagnostics() -> str:
        res = ps_call(
            "Get-CimInstance Win32_Process | Where-Object { $_.Name -in @('powershell.exe','pwsh.exe','cmd.exe') } | "
            "ForEach-Object { $_.ProcessId.ToString() + ' ' + $_.CommandLine }",
            what="installer process diagnostics",
        )
        return (res.stdout or "")[-4000:]

    def installer_call(
        *extra: str,
        game: Optional[Path] = None,
        timeout: int = DEFAULT_TIMEOUT,
        script: Optional[Path] = None,
    ) -> SimpleNamespace:
        target_script = script or installer_path
        game_arg = game or game_dir
        # HIGH-5 mutex hygiene: the installer serializes operations with a named
        # mutex. Give the previous (already exited) installer process a bounded
        # grace period to have its mutex ownership fully released before starting
        # the next scenario. If the mutex still looks busy, the operation is
        # retried a few times (the mutex rejection performs no filesystem work,
        # so a retry is safe); a genuine concurrent installer will keep failing.
        for _ in range(40):
            if _mutex_free_probe():
                break
            time.sleep(0.25)
        parts = [f"& '{target_script}'", f"-GameDir '{game_arg}'"]
        parts.extend(extra)
        command = " ".join(parts)
        last: Optional[SimpleNamespace] = None
        for attempt in range(3):
            last = ps_call(command, timeout=timeout, what="installer")
            combined = last.stdout + "\n" + last.stderr
            if "Another SizeScoreMod installer operation is already running" not in combined:
                return last
            time.sleep(1.0)
        print("WARNING: installer mutex stayed busy; process diagnostics follow:", file=sys.stderr)
        print(_installer_process_diagnostics(), file=sys.stderr)
        return last

    def require_exit(res: SimpleNamespace, expected: int, what: str) -> None:
        if res.returncode != expected:
            raise AssertionError(
                f"{what}: expected exit code {expected}, got {res.returncode}\n"
                f"--- stdout ---\n{res.stdout}\n--- stderr ---\n{res.stderr}"
            )

    def require_output(res: SimpleNamespace, needle: str, what: str) -> None:
        combined = res.stdout + "\n" + res.stderr
        if needle not in combined:
            raise AssertionError(f"{what}: expected {needle!r} in installer output:\n{combined}")

    # AUDIT-29: the cross-session lock file is a permanent coordination file
    # next to the mod tree (it only holds pid/timestamp), not a transaction.
    LOCK_FILE_NAME = ".SizeScoreMod.install.lock"

    def no_transaction_leftovers() -> None:
        leftovers = [
            p.name
            for p in mods_dir.iterdir()
            if p.name.startswith(".SizeScoreMod.") and p.name != LOCK_FILE_NAME
        ]
        require(not leftovers, f"Staging/backup leftovers must be cleaned up: {leftovers}")

    def cleanup_game_state(game: Path) -> None:
        """Removes any SizeScoreMod state from a fixture game (test hygiene)."""
        fixture_mods = game / "Chameleon" / "Binaries" / "Win64" / "ue4ss" / "Mods"
        if not fixture_mods.is_dir():
            return
        for entry in fixture_mods.iterdir():
            name = entry.name
            if name == LOCK_FILE_NAME:
                continue
            if name.startswith(".SizeScoreMod.") or name.startswith("SizeScoreMod.config.lua.bak"):
                if entry.is_dir():
                    shutil.rmtree(entry, ignore_errors=True)
                else:
                    entry.unlink()
            elif name == "SizeScoreMod" and entry.is_dir():
                shutil.rmtree(entry, ignore_errors=True)

    def no_game_leftovers(game: Path, what: str) -> None:
        fixture_mods = game / "Chameleon" / "Binaries" / "Win64" / "ue4ss" / "Mods"
        leftovers = [
            p.name
            for p in fixture_mods.iterdir()
            if p.name.startswith(".SizeScoreMod.") and p.name != LOCK_FILE_NAME
        ]
        require(not leftovers, f"{what}: staging/backup leftovers must be cleaned up: {leftovers}")

    def tree_snapshot(root: Path) -> dict[str, str]:
        """Path -> SHA-256 for every file below root (byte-identity checks)."""
        return {
            str(p.relative_to(root)).replace("\\", "/"): hashlib.sha256(p.read_bytes()).hexdigest()
            for p in sorted(root.rglob("*"))
            if p.is_file()
        }

    # 9a: Fresh install
    scenario("fresh install with real UE4SS v4.0.0.0 version/proxy checks")
    r1 = installer_call("-NoBuild")
    require_exit(r1, 0, "Fresh install")
    require((target_dir / "enabled.txt").is_file(), "Fresh install: enabled.txt missing")
    require((target_dir / "Scripts" / "main.lua").is_file(), "Fresh install: main.lua missing")
    require((target_dir / "bin" / "SizeScoreHook.dll").is_file(), "Fresh install: DLL missing")
    require((target_dir / "bin" / "SizeScoreHook.sha256").is_file(), "Fresh install: manifest missing")
    require((target_dir / "runtime").is_dir(), "Fresh install: runtime dir missing")
    # AUDIT-22: honest scope - the installer may not claim the loader was
    # "verified"; it reports exactly the OFFLINE checks and that runtime loading
    # was not tested.
    require_output(r1, "UE4SS offline checks passed", "Fresh install")
    require_output(r1, "NOT tested", "Fresh install: honest runtime-scope note")
    combined_r1 = (r1.stdout + "\n" + r1.stderr).lower()
    require("ue4ss verified" not in combined_r1, f"Fresh install: must not claim 'UE4SS verified':\n{r1.stdout}")
    no_transaction_leftovers()

    # 9b: Upgrade preserves user config.lua and replaces shipped files
    scenario("upgrade preserves user config.lua and runtime diagnostics and replaces shipped files")
    user_cfg = "-- user custom\nreturn { max_multiplier = 4.2 }\n"
    (target_dir / "Scripts" / "config.lua").write_text(user_cfg, encoding="utf-8")
    (target_dir / "Scripts" / "config_defaults.lua").write_text("-- old overwritten", encoding="utf-8")
    legacy_runtime = target_dir / "runtime"
    instance_runtime = legacy_runtime / "i_0123abcd"
    instance_runtime.mkdir()
    (legacy_runtime / "status.txt").write_bytes(b"reason=legacy\n")
    (instance_runtime / "status.txt").write_bytes(b"reason=private_lobby_allowed\n")
    (instance_runtime / "trail.prev.txt").write_bytes(b"stage=native_push\n")
    (instance_runtime / "config.cfg").write_bytes(b"enabled=1\n")
    (instance_runtime / "stats.1234.tmp").write_bytes(b"incomplete\n")
    r2 = installer_call("-NoBuild")
    require_exit(r2, 0, "Upgrade install")
    require(
        (target_dir / "Scripts" / "config.lua").read_text(encoding="utf-8") == user_cfg,
        "Upgrade must preserve the user config.lua",
    )
    require(
        (target_dir / "Scripts" / "config_defaults.lua").read_text(encoding="utf-8") != "-- old overwritten",
        "Upgrade must replace shipped config_defaults.lua",
    )
    require((legacy_runtime / "status.txt").read_bytes() == b"reason=legacy\n",
            "Upgrade must preserve the legacy status snapshot")
    require((instance_runtime / "status.txt").read_bytes() == b"reason=private_lobby_allowed\n"
            and (instance_runtime / "trail.prev.txt").read_bytes() == b"stage=native_push\n",
            "Upgrade must preserve each process's diagnostic snapshots")
    require(not (instance_runtime / "config.cfg").exists() and not (instance_runtime / "stats.1234.tmp").exists(),
            "Upgrade must discard stale IPC commands and temporary writes")

    # 9c: Stale DLL rejected under -NoBuild without modifying existing installation
    scenario("stale DLL rejected under -NoBuild without touching the target")
    repo_copy = inst_root / "RepoCopy"
    shutil.copytree(
        ROOT,
        repo_copy,
        ignore=shutil.ignore_patterns(
            ".git", "graphify-out", "runtime", ".audit", ".agents", "__pycache__", "*.pyc", "*.tmp"
        ),
    )
    stale_installer = repo_copy / "Install-SizeScoreMod.ps1"
    fake_dll_bytes = b"FAKE_STALE_DLL"
    (repo_copy / "Mod" / "SizeScoreMod" / "bin" / "SizeScoreHook.dll").write_bytes(fake_dll_bytes)
    r3 = installer_call("-NoBuild", script=stale_installer)
    require(r3.returncode != 0, "Expected -NoBuild with stale DLL to fail")
    combined3 = (r3.stdout + r3.stderr).lower()
    require("stale" in combined3 or "manifest" in combined3, f"Unclear stale-DLL rejection:\n{r3.stdout}\n{r3.stderr}")
    require(
        (target_dir / "bin" / "SizeScoreHook.dll").read_bytes() == dll_src.read_bytes(),
        "Old DLL must remain intact on stale rejection",
    )
    require(
        (target_dir / "Scripts" / "config.lua").read_text(encoding="utf-8") == user_cfg,
        "Old config must remain intact on stale rejection",
    )

    # 9d: MED-18: mid-swap failure rollback. The Move-Item wrapper records every
    # move and throws on move #2; the test proves the failure happened MID-SWAP
    # (move #1 executed), that move #2 was the one that threw, and that the exact
    # installer rollback messages are printed.
    scenario("MED-18 mid-swap failure rollback (proven mid-swap, exact messages)")
    (target_dir / "Scripts" / "sentinel_old.txt").write_text("old_tree_marker", encoding="utf-8")
    marker_path = inst_root / "move_marker.txt"
    rollback_script = inst_root / "rollback_mock.ps1"
    # NOTE: $global: is used (not $script:) because the wrapper function is called
    # from INSIDE Install-SizeScoreMod.ps1, where $script: would resolve to that
    # script's scope - the move marker would bind to $null.
    rollback_script.write_text(
        "$global:SizeScoreMoveCount = 0\n"
        f"$global:SizeScoreMoveMarker = '{marker_path}'\n"
        "function Move-Item {\n"
        "    [CmdletBinding()]\n"
        "    param([string]$Path, [string]$Destination, [switch]$Force, [string]$LiteralPath)\n"
        "    $global:SizeScoreMoveCount++\n"
        "    [IO.File]::AppendAllText($global:SizeScoreMoveMarker, "
        "('MOVE' + $global:SizeScoreMoveCount + \"`n\"))\n"
        "    if ($global:SizeScoreMoveCount -eq 2) { throw 'Simulated mid-swap failure' }\n"
        "    $src = $LiteralPath\n"
        "    if (-not $src) { $src = $Path }\n"
        "    Microsoft.PowerShell.Management\\Move-Item -LiteralPath $src -Destination $Destination -Force:$Force -ErrorAction Stop\n"
        "}\n"
        f"& '{installer_path}' -GameDir '{game_dir}' -NoBuild\n",
        encoding="utf-8",
    )
    if marker_path.exists():
        marker_path.unlink()
    r4 = run_proc(
        ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(rollback_script)],
        timeout=DEFAULT_TIMEOUT,
        what="rollback scenario",
    )
    require(r4.returncode != 0, "Expected simulated mid-swap failure to make the installer fail")
    require(
        marker_path.is_file(),
        "MED-18: Move-Item wrapper must have recorded the moves\n"
        f"--- stdout ---\n{r4.stdout}\n--- stderr ---\n{r4.stderr}",
    )
    moves = [line.strip() for line in marker_path.read_text(encoding="utf-8").splitlines() if line.strip()]
    require(len(moves) >= 2 and moves[0] == "MOVE1",
            f"MED-18: the first swap move must have executed before the failure (moves={moves})")
    require(moves[1] == "MOVE2",
            f"MED-18: move #2 must be the failing mid-swap move (moves={moves})")
    require(len(moves) >= 3 and moves[2] == "MOVE3",
            f"MED-18: rollback restore must be the third move (moves={moves})")
    combined4 = r4.stdout + "\n" + r4.stderr
    require(
        "ERROR: Installation failed: Simulated mid-swap failure" in combined4,
        f"MED-18: exact installer failure message missing:\n{combined4}",
    )
    require(
        "Rollback complete: previous installation restored to" in combined4,
        f"MED-18: exact rollback-success message missing:\n{combined4}",
    )
    require(
        (target_dir / "Scripts" / "sentinel_old.txt").read_text(encoding="utf-8") == "old_tree_marker",
        "Full old tree must be restored on rollback",
    )
    require((target_dir / "Scripts" / "config.lua").read_text(encoding="utf-8") == user_cfg,
            "Rollback must restore the user config.lua")
    require((target_dir / "bin" / "SizeScoreHook.dll").read_bytes() == dll_src.read_bytes(),
            "Rollback must restore the old DLL")
    no_transaction_leftovers()

    # 9e: Uninstall backs up a custom config.lua, prints the backup path, removes runtime\
    scenario("uninstall backs up custom config.lua (prints path), removes runtime, keeps sibling mod")
    (target_dir / "runtime" / "stats.txt").write_text("abi_ok=1\n", encoding="utf-8")
    if backup_path.exists():
        backup_path.unlink()
    r5 = installer_call("-Uninstall")
    require_exit(r5, 0, "Uninstall")
    require(not target_dir.exists(), "SizeScoreMod directory should be removed")
    require((sibling_mod / "keep.txt").is_file(), "Sibling mod must remain untouched")
    require(backup_path.is_file(), "Custom config.lua must be backed up before uninstall")
    require(backup_path.read_text(encoding="utf-8") == user_cfg, "Backup must contain the user config")
    require_output(r5, str(backup_path), "Uninstall backup path")
    require_output(r5, "Your settings are preserved at:", "Uninstall backup preservation message")
    require("runtime artifact" in r5.stdout.lower(), f"Leftover runtime files must be reported:\n{r5.stdout}")

    # 9f: -KeepConfig:$false removes the config without a backup (explicit opt-out)
    scenario("-KeepConfig:$false removes config.lua without creating a backup")
    if backup_path.exists():
        backup_path.unlink()
    r6_install = installer_call("-NoBuild")
    require_exit(r6_install, 0, "Reinstall")
    (target_dir / "Scripts" / "config.lua").write_text(user_cfg, encoding="utf-8")
    r6 = installer_call("-Uninstall", "-KeepConfig:$false")
    require_exit(r6, 0, "Uninstall -KeepConfig:$false")
    require(not backup_path.exists(), "No backup may be created with -KeepConfig:$false")
    require_output(r6, "KeepConfig", "Explicit no-backup deletion")
    require(not target_dir.exists(), "Target must be removed by -KeepConfig:$false uninstall")

    # 9g: A config.lua identical to the shipped template needs no backup
    scenario("uninstall skips the backup when config.lua matches the shipped template")
    template_cfg = (MOD_ROOT / "Scripts" / "config.lua").read_text(encoding="utf-8")
    r7_install = installer_call("-NoBuild")
    require_exit(r7_install, 0, "Reinstall")
    (target_dir / "Scripts" / "config.lua").write_text(template_cfg, encoding="utf-8")
    r7 = installer_call("-Uninstall")
    require_exit(r7, 0, "Uninstall template config")
    require(not backup_path.exists(), "Template-equal config must not produce a backup")
    require("shipped template" in r7.stdout.lower(), f"Template-equal handling must be reported:\n{r7.stdout}")
    require(not target_dir.exists(), "Target must be removed")

    # 9h: Uninstall removes leftover .SizeScoreMod.staging.* transaction dirs
    #     (CRIT-1: backups are no longer silently deleted; see 9o/9p/9q/9r).
    scenario("uninstall removes leftover staging transaction directories")
    r8_install = installer_call("-NoBuild")
    require_exit(r8_install, 0, "Reinstall")
    leftover_staging = mods_dir / ".SizeScoreMod.staging.deadbeef"
    leftover_staging.mkdir()
    (leftover_staging / "junk.txt").write_text("junk", encoding="utf-8")
    r8 = installer_call("-Uninstall")
    require_exit(r8, 0, "Uninstall staging leftovers")
    require(not leftover_staging.exists(), "Leftover staging dirs must be removed")
    require("leftover transaction" in r8.stdout.lower(), f"Leftover cleanup must be reported:\n{r8.stdout}")
    no_transaction_leftovers()

    # 9i: CRIT-1(a): -Uninstall with a MISSING target but a COMPLETE leftover
    #     backup must RESTORE it (never silently delete the only copy) and then
    #     preserve the user config in SizeScoreMod.config.lua.bak.
    scenario("CRIT-1 -Uninstall restores a complete leftover backup instead of deleting it")
    r9a_install = installer_call("-NoBuild")
    require_exit(r9a_install, 0, "CRIT-1 reinstall")
    (target_dir / "Scripts" / "config.lua").write_text(user_cfg, encoding="utf-8")
    interrupted_backup = mods_dir / ".SizeScoreMod.backup.crit1cafe"
    if interrupted_backup.exists():
        shutil.rmtree(interrupted_backup)
    os.rename(target_dir, interrupted_backup)  # simulate a crash between the two swap renames
    require(not target_dir.exists(), "CRIT-1 fixture: target must be missing before uninstall")
    if backup_path.exists():
        backup_path.unlink()
    r9a = installer_call("-Uninstall")
    combined9a = r9a.stdout + "\n" + r9a.stderr
    if r9a.returncode == 0:
        require_output(r9a, "found a transaction backup:", "CRIT-1 uninstall warning")
        require_output(r9a, "Restored previous installation from interrupted update:", "CRIT-1 restore message")
        require(not target_dir.exists(), "CRIT-1: target must be removed by the uninstall after restore")
        require(not interrupted_backup.exists(), "CRIT-1: the consumed backup must be removed")
        require(backup_path.is_file(), "CRIT-1: recovered custom config.lua must be preserved in the .bak")
        require(
            backup_path.read_text(encoding="utf-8") == user_cfg,
            "CRIT-1: preserved .bak must contain the user's exact config text",
        )
    else:
        # (or abort non-zero) is also acceptable, but nothing may be deleted.
        require(interrupted_backup.is_dir(), f"CRIT-1: refusing must keep the backup intact:\n{combined9a}")
        require_output(r9a, "Nothing was deleted.", "CRIT-1 abort message")
    no_transaction_leftovers()

    # 9j: CRIT-1(b): -Uninstall with a MISSING target and only an INCOMPLETE
    #     backup must abort non-zero and delete NOTHING.
    scenario("CRIT-1 -Uninstall with an incomplete backup aborts and deletes nothing")
    incomplete_backup = mods_dir / ".SizeScoreMod.backup.crit1dead"
    if incomplete_backup.exists():
        shutil.rmtree(incomplete_backup)
    (incomplete_backup / "Scripts").mkdir(parents=True)
    (incomplete_backup / "Scripts" / "config.lua").write_text(user_cfg, encoding="utf-8")
    if target_dir.exists():
        shutil.rmtree(target_dir)
    if backup_path.exists():
        backup_path.unlink()
    r9b = installer_call("-Uninstall")
    if r9b.returncode != 0:
        require_output(r9b, "Nothing was deleted.", "CRIT-1 incomplete-backup abort")
        require(incomplete_backup.is_dir(), "CRIT-1: incomplete backup must be preserved on abort")
    else:
        # If the installer chose to recover the config instead, it must have
        # preserved the user text rather than silently discarding it.
        require(
            backup_path.is_file() and backup_path.read_text(encoding="utf-8") == user_cfg,
            "CRIT-1: incomplete backup config text must be preserved if uninstall proceeds",
        )
    if incomplete_backup.exists():
        shutil.rmtree(incomplete_backup)
    no_transaction_leftovers()

    # 9k: CRIT-1(c): a plain INSTALL with a missing target but a COMPLETE leftover
    #     backup restores it first, then performs a normal install that preserves
    #     the recovered user config.
    scenario("CRIT-1 install restores a complete leftover backup and preserves its config")
    r9c_install = installer_call("-NoBuild")
    require_exit(r9c_install, 0, "CRIT-1 install fixture")
    (target_dir / "Scripts" / "config.lua").write_text(user_cfg, encoding="utf-8")
    interrupted_backup2 = mods_dir / ".SizeScoreMod.backup.crit1beef"
    if interrupted_backup2.exists():
        shutil.rmtree(interrupted_backup2)
    os.rename(target_dir, interrupted_backup2)
    r9c = installer_call("-NoBuild")
    combined9c = r9c.stdout + "\n" + r9c.stderr
    require_exit(r9c, 0, "CRIT-1 install over leftover backup")
    require_output(r9c, "found a transaction backup:", "CRIT-1 install warning")
    require_output(r9c, "Restored previous installation from interrupted update:", "CRIT-1 install restore")
    require(target_dir.is_dir(), "CRIT-1 install: target must be installed")
    require(not interrupted_backup2.exists(), "CRIT-1 install: consumed backup must be removed")
    require(
        (target_dir / "Scripts" / "config.lua").read_text(encoding="utf-8") == user_cfg,
        "CRIT-1 install: recovered user config.lua must be installed",
    )
    no_transaction_leftovers()

    # 9l: CRIT-1(d)/AUDIT-02: a leftover backup holding ONLY Scripts\config.lua
    #     is recovered as the user config by a normal install, and the backup
    #     itself is PRESERVED (incomplete backups may hold user data).
    scenario("CRIT-1 install recovers a config.lua-only leftover backup (backup preserved)")
    if target_dir.exists():
        r9d_uninstall = installer_call("-Uninstall")
        require_exit(r9d_uninstall, 0, "CRIT-1 config-only fixture cleanup")
        if backup_path.exists():
            backup_path.unlink()
    config_only_backup = mods_dir / ".SizeScoreMod.backup.crit1face"
    if config_only_backup.exists():
        shutil.rmtree(config_only_backup)
    (config_only_backup / "Scripts").mkdir(parents=True)
    (config_only_backup / "Scripts" / "config.lua").write_text(user_cfg, encoding="utf-8")
    r9d = installer_call("-NoBuild")
    require_exit(r9d, 0, "CRIT-1 config-only install")
    require_output(r9d, "Recovered user config.lua from interrupted update:", "CRIT-1 config-only recovery")
    require_output(r9d, str(config_only_backup), "CRIT-1 config-only recovery path")
    require(
        config_only_backup.is_dir()
        and (config_only_backup / "Scripts" / "config.lua").read_text(encoding="utf-8") == user_cfg,
        "AUDIT-02: an incomplete config-only backup must be preserved with its user data",
    )
    require(
        (target_dir / "Scripts" / "config.lua").read_text(encoding="utf-8") == user_cfg,
        "CRIT-1: recovered config.lua must be installed",
    )
    shutil.rmtree(config_only_backup, ignore_errors=True)
    no_transaction_leftovers()

    # 9m: A game process running FROM THE TARGET INSTALLATION aborts both
    #     install and uninstall before touching the target. The guard is scoped
    #     to the target image path, not the process name (see 9ae).
    scenario("running target-installation game aborts install and uninstall")
    r10_install = installer_call("-NoBuild")
    require_exit(r10_install, 0, "Reinstall before running-game scenario")
    target_dll_before = (target_dir / "bin" / "SizeScoreHook.dll").read_bytes()
    fake_exe = win64_dir / "PenguinHotel-Win64-Shipping.exe"  # INSIDE the fixture GameDir
    shutil.copy2(Path(os.environ.get("SystemRoot", r"C:\Windows")) / "System32" / "cmd.exe", fake_exe)
    fake_proc = subprocess.Popen(
        [str(fake_exe), "/c", "ping", "-n", "120", "127.0.0.1"],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
    )
    try:
        detected = False
        escaped_fake_exe = str(fake_exe).replace("'", "''")
        for _ in range(20):
            if ps_exit(
                "$p = Get-Process -Name 'PenguinHotel-Win64-Shipping' -ErrorAction SilentlyContinue | "
                f"Where-Object {{ $_.Path -ieq '{escaped_fake_exe}' }}; "
                "if ($p) { exit 0 } else { exit 1 }"
            ) == 0:
                detected = True
                break
            time.sleep(0.5)
        require(detected, "Fake fixture PenguinHotel-Win64-Shipping.exe process was not detected")
        r10a = installer_call("-NoBuild")
        require(r10a.returncode != 0, "Install must abort while the target game is running")
        combined10a = r10a.stdout + "\n" + r10a.stderr
        require("PenguinHotel-Win64-Shipping" in combined10a, "Abort must name the running game")
        require("PID" in combined10a, "Abort must name the process PID")
        require(str(fake_exe).lower() in combined10a.lower(), "Abort must name the target image path/reason")
        r10b = installer_call("-Uninstall")
        require(r10b.returncode != 0, "Uninstall must abort while the target game is running")
        require("PenguinHotel-Win64-Shipping" in (r10b.stdout + r10b.stderr), "Abort must name the running game")
        require(target_dir.is_dir(), "Aborted install/uninstall must leave the installation intact")
        require(
            (target_dir / "bin" / "SizeScoreHook.dll").read_bytes() == target_dll_before,
            "Aborted uninstall must not modify the DLL",
        )
    finally:
        run_proc(["taskkill", "/F", "/T", "/PID", str(fake_proc.pid)], timeout=DEFAULT_TIMEOUT, what="taskkill fake game")
        try:
            fake_proc.wait(timeout=10)
        except Exception:  # noqa: BLE001
            try:
                fake_proc.kill()
            except Exception:  # noqa: BLE001
                pass
    r10_cleanup = installer_call("-Uninstall")
    require_exit(r10_cleanup, 0, "Cleanup uninstall")

    # 9n: Missing UE4SS.dll aborts before any target write
    scenario("missing UE4SS.dll aborts before any target write")
    game_missing = make_fake_game(inst_root / "GameMissingUe4ss", with_dll=False)
    r11 = installer_call("-NoBuild", game=game_missing)
    require(r11.returncode != 0, "Install must fail when ue4ss\\UE4SS.dll is missing")
    require("UE4SS" in (r11.stdout + r11.stderr), "Missing-UE4SS failure must name UE4SS")
    missing_mods = game_missing / "Chameleon" / "Binaries" / "Win64" / "ue4ss" / "Mods"
    require(
        not (missing_mods / "SizeScoreMod").exists(),
        "No target tree may be created before the UE4SS check fails",
    )

    # 9o: Non-allowlisted UE4SS FileVersion aborts with the allowlist message
    scenario("non-allowlisted UE4SS FileVersion (5.0.0.0) aborts with allowlist message")
    game_wrong_ver = make_fake_game(inst_root / "GameWrongUe4ss", ue4ss_version="5.0.0.0")
    r12 = installer_call("-NoBuild", game=game_wrong_ver)
    require(r12.returncode != 0, "Install must fail on a non-allowlisted UE4SS version")
    combined12 = r12.stdout + r12.stderr
    require("5.0.0.0" in combined12 and "4.0.0.0" in combined12, f"Allowlist message must name both versions:\n{combined12}")

    # 9p: Missing loader proxy aborts before any target write
    scenario("missing UE4SS loader proxy aborts before any target write")
    game_no_proxy = make_fake_game(inst_root / "GameNoProxy", with_proxy=False)
    r13 = installer_call("-NoBuild", game=game_no_proxy)
    require(r13.returncode != 0, "Install must fail when the UE4SS loader proxy is missing")
    combined13 = r13.stdout + r13.stderr
    require(
        "UE4SS" in combined13 and ("dwmapi.dll" in combined13 or "winmm.dll" in combined13),
        f"Loader proxy message must name the expected proxies:\n{combined13}",
    )
    no_proxy_mods = game_no_proxy / "Chameleon" / "Binaries" / "Win64" / "ue4ss" / "Mods"
    require(
        not (no_proxy_mods / "SizeScoreMod").exists(),
        "No target tree may be created before the proxy check fails",
    )

    # 9q: Auto-rebuild path REALLY builds a fresh DLL from native source
    scenario("installer auto-rebuilds a stale DLL from native source (real build)")
    r14 = installer_call(timeout=BUILD_TIMEOUT, script=stale_installer)
    require_exit(r14, 0, "Auto-rebuild install")
    combined14 = (r14.stdout + r14.stderr).lower()
    require("rebuild" in combined14, f"Installer must report the rebuild:\n{r14.stdout}")
    rebuilt_dll = repo_copy / "Mod" / "SizeScoreMod" / "bin" / "SizeScoreHook.dll"
    require(rebuilt_dll.is_file(), "build.bat did not produce the native DLL in the temp repo copy")
    require(rebuilt_dll.read_bytes() != fake_dll_bytes, "DLL was not actually rebuilt")
    rebuilt_manifest = repo_copy / "Mod" / "SizeScoreMod" / "bin" / "SizeScoreHook.sha256"
    require(rebuilt_manifest.is_file(), "build.bat did not emit the DLL manifest")
    installed_dll = target_dir / "bin" / "SizeScoreHook.dll"
    require(installed_dll.read_bytes() == rebuilt_dll.read_bytes(), "Installed DLL must be the rebuilt artifact")
    built_source_hash = normalized_text_sha256(repo_copy / "native" / "SizeScoreHook.cpp")
    require(
        f"source_sha256={built_source_hash}" in rebuilt_manifest.read_text(encoding="utf-8").lower(),
        "Rebuilt manifest must reference the current native source hash",
    )

    # 9r: Source changed, but DLL+manifest remain self-consistent -> -NoBuild
    #     rejection (AUDIT_v2 M12)
    scenario("source changed while DLL+manifest stay self-consistent is rejected by -NoBuild")
    changed_source = repo_copy / "native" / "SizeScoreHook.cpp"
    original_source = changed_source.read_text(encoding="utf-8-sig")
    changed_source.write_text(
        original_source.rstrip("\n") + "\n// audit-test: simulated source change without rebuild\n",
        encoding="utf-8",
    )
    target_dll_hash_before = hashlib.sha256((target_dir / "bin" / "SizeScoreHook.dll").read_bytes()).hexdigest()
    r15 = installer_call("-NoBuild", script=stale_installer)
    require(r15.returncode != 0, "Installer must reject a source change without a rebuild under -NoBuild")
    target_dll_hash_after = hashlib.sha256((target_dir / "bin" / "SizeScoreHook.dll").read_bytes()).hexdigest()
    require(target_dll_hash_after == target_dll_hash_before, "Rejected install must not modify the target DLL")
    combined15 = (r15.stdout + r15.stderr).lower()
    require("stale" in combined15 or "manifest" in combined15, f"Unclear self-consistent-stale rejection:\n{r15.stdout}\n{r15.stderr}")

    # -----------------------------------------------------------------------
    # PROJECT_AUDIT regression scenarios (01, 02, 03, 14, 21, 22, 29).
    # Every scenario uses disposable temp fixtures only; the real game is never
    # touched.
    # -----------------------------------------------------------------------

    # 9s: AUDIT-03 - a folder named SizeScoreMod that is not a mod installation
    #     must be left byte-for-byte unchanged and the operation must fail.
    scenario("AUDIT-03 foreign folder named SizeScoreMod is rejected byte-identical")
    cleanup_game_state(game_dir)
    target_dir.mkdir(parents=True)
    (target_dir / "foreign_note.txt").write_text("FOREIGN ONLY - not a mod install\n", encoding="utf-8")
    (target_dir / "sub").mkdir()
    (target_dir / "sub" / "data.bin").write_bytes(b"\x00\x01foreign\x02\x03")
    foreign_before = tree_snapshot(target_dir)
    r_foreign_install = installer_call("-NoBuild")
    require(r_foreign_install.returncode != 0, "AUDIT-03: install over a foreign folder must fail")
    require_output(
        r_foreign_install,
        "does not look like a SizeScoreMod installation",
        "AUDIT-03 install ownership error",
    )
    require(
        tree_snapshot(target_dir) == foreign_before,
        "AUDIT-03: the foreign folder must stay byte-for-byte identical after a failed install",
    )
    r_foreign_uninstall = installer_call("-Uninstall")
    require(r_foreign_uninstall.returncode != 0, "AUDIT-03: uninstall over a foreign folder must fail")
    require_output(
        r_foreign_uninstall,
        "does not look like a SizeScoreMod installation",
        "AUDIT-03 uninstall ownership error",
    )
    require(
        tree_snapshot(target_dir) == foreign_before,
        "AUDIT-03: the foreign folder must stay byte-for-byte identical after a failed uninstall",
    )
    shutil.rmtree(target_dir)
    no_transaction_leftovers()

    # 9t: AUDIT-01 - a legacy .SizeScoreMod.renamecheck tree (from the removed
    #     live-tree rename probe) can hold the ONLY custom config.lua.
    scenario("AUDIT-01 custom config inside an old .renamecheck tree survives install+uninstall")
    cleanup_game_state(game_dir)
    renamecheck_cfg = mods_dir / ".SizeScoreMod.renamecheck.audit01"
    (renamecheck_cfg / "Scripts").mkdir(parents=True)
    (renamecheck_cfg / "Scripts" / "config.lua").write_text(user_cfg, encoding="utf-8")
    r_rc_install = installer_call("-NoBuild")
    require_exit(r_rc_install, 0, "AUDIT-01 install with renamecheck-only config")
    require_output(r_rc_install, str(renamecheck_cfg), "AUDIT-01 renamecheck recovery path printed")
    require(
        (target_dir / "Scripts" / "config.lua").read_text(encoding="utf-8") == user_cfg,
        "AUDIT-01: the only custom config inside a .renamecheck tree must be recovered into the install",
    )
    r_rc_uninstall = installer_call("-Uninstall")
    require_exit(r_rc_uninstall, 0, "AUDIT-01 uninstall after renamecheck recovery")
    require(
        backup_path.is_file() and backup_path.read_text(encoding="utf-8") == user_cfg,
        "AUDIT-01: the recovered custom config must still be available after uninstall",
    )
    require(
        (renamecheck_cfg / "Scripts" / "config.lua").is_file(),
        "AUDIT-01: the leftover .renamecheck recovery directory must be preserved",
    )
    shutil.rmtree(renamecheck_cfg)
    if backup_path.exists():
        backup_path.unlink()
    no_transaction_leftovers()

    # 9u: AUDIT-01 - uninstall itself must recognise a complete legacy
    #     .renamecheck tree, restore it, and preserve its custom config.
    scenario("AUDIT-01 uninstall restores a complete legacy write-probe tree and keeps its config")
    cleanup_game_state(game_dir)
    require_exit(installer_call("-NoBuild"), 0, "AUDIT-01 complete-renamecheck fixture install")
    (target_dir / "Scripts" / "config.lua").write_text(user_cfg, encoding="utf-8")
    renamecheck_complete = mods_dir / ".SizeScoreMod.renamecheck.audit01b"
    os.rename(target_dir, renamecheck_complete)  # simulated interrupted probe
    r_rc_uninstall2 = installer_call("-Uninstall")
    require_exit(r_rc_uninstall2, 0, "AUDIT-01 uninstall restore of complete renamecheck tree")
    require_output(r_rc_uninstall2, "write-probe recovery directory", "AUDIT-01 recovery kind")
    require_output(
        r_rc_uninstall2,
        "Restored previous installation from interrupted update:",
        "AUDIT-01 restore message",
    )
    require(not target_dir.exists(), "AUDIT-01: the restored installation must be uninstalled")
    require(not renamecheck_complete.exists(), "AUDIT-01: the consumed renamecheck tree must be moved")
    require(
        backup_path.is_file() and backup_path.read_text(encoding="utf-8") == user_cfg,
        "AUDIT-01: the restored custom config must be preserved in the config backup",
    )
    if backup_path.exists():
        backup_path.unlink()
    no_transaction_leftovers()

    # 9v: AUDIT-02 - uninstall of an active install with the template config
    #     must NOT purge a separate backup holding a custom config.
    scenario("AUDIT-02 uninstall preserves an independent backup with a custom config")
    cleanup_game_state(game_dir)
    require_exit(installer_call("-NoBuild"), 0, "AUDIT-02 fixture install")
    template_cfg = (MOD_ROOT / "Scripts" / "config.lua").read_text(encoding="utf-8")
    (target_dir / "Scripts" / "config.lua").write_text(template_cfg, encoding="utf-8")
    independent_backup = mods_dir / ".SizeScoreMod.backup.audit02"
    (independent_backup / "Scripts").mkdir(parents=True)
    (independent_backup / "Scripts" / "config.lua").write_text(user_cfg, encoding="utf-8")
    r_indep_uninstall = installer_call("-Uninstall")
    require_exit(r_indep_uninstall, 0, "AUDIT-02 uninstall with independent backup")
    require(not target_dir.exists(), "AUDIT-02: the active installation must be removed")
    require(
        (independent_backup / "Scripts" / "config.lua").read_text(encoding="utf-8") == user_cfg,
        "AUDIT-02: an independent backup must never be deleted automatically",
    )
    require_output(r_indep_uninstall, str(independent_backup), "AUDIT-02 backup path printed")
    require(not backup_path.exists(), "AUDIT-02: a template config must not create a config backup")
    shutil.rmtree(independent_backup)
    no_transaction_leftovers()

    # 9w: AUDIT-02 - an upgrade retires only its own verified transaction backup
    #     and preserves a separate backup holding user data.
    scenario("AUDIT-02 upgrade preserves a separate backup and retires only its own transaction backup")
    cleanup_game_state(game_dir)
    require_exit(installer_call("-NoBuild"), 0, "AUDIT-02 upgrade fixture install")
    separate_backup = mods_dir / ".SizeScoreMod.backup.audit02b"
    (separate_backup / "Scripts").mkdir(parents=True)
    (separate_backup / "Scripts" / "config.lua").write_text(user_cfg, encoding="utf-8")
    r_upgrade_backup = installer_call("-NoBuild")
    require_exit(r_upgrade_backup, 0, "AUDIT-02 upgrade with a separate backup present")
    require(
        (separate_backup / "Scripts" / "config.lua").read_text(encoding="utf-8") == user_cfg,
        "AUDIT-02: an upgrade must preserve a separate backup",
    )
    require_output(r_upgrade_backup, str(separate_backup), "AUDIT-02 upgrade preserved-backup path")
    remaining_backups = sorted(
        p.name for p in mods_dir.iterdir() if p.name.startswith(".SizeScoreMod.backup.")
    )
    require(
        remaining_backups == [separate_backup.name],
        f"AUDIT-02: only the independent backup may survive the upgrade, found {remaining_backups}",
    )
    shutil.rmtree(separate_backup)
    no_transaction_leftovers()

    # 9x: AUDIT-02 - ambiguous recovery must print exact paths and abort before
    #     deleting anything.
    scenario("AUDIT-02 ambiguous leftover installations abort before deleting anything")
    cleanup_game_state(game_dir)
    require_exit(installer_call("-NoBuild"), 0, "AUDIT-02 ambiguity fixture install")
    ambiguous_one = mods_dir / ".SizeScoreMod.backup.amb1"
    ambiguous_two = mods_dir / ".SizeScoreMod.backup.amb2"
    os.rename(target_dir, ambiguous_one)
    shutil.copytree(ambiguous_one, ambiguous_two)
    r_amb_install = installer_call("-NoBuild")
    require(r_amb_install.returncode != 0, "AUDIT-02: ambiguous recovery must fail the install")
    require_output(r_amb_install, "Refusing to guess", "AUDIT-02 ambiguity message")
    require_output(r_amb_install, str(ambiguous_one), "AUDIT-02 ambiguity path 1")
    require_output(r_amb_install, str(ambiguous_two), "AUDIT-02 ambiguity path 2")
    require(ambiguous_one.is_dir() and ambiguous_two.is_dir(), "AUDIT-02: ambiguous copies must be preserved")
    require(not target_dir.exists(), "AUDIT-02: nothing may be installed on an ambiguous abort")
    r_amb_uninstall = installer_call("-Uninstall")
    require(r_amb_uninstall.returncode != 0, "AUDIT-02: ambiguous recovery must fail the uninstall")
    require(ambiguous_one.is_dir() and ambiguous_two.is_dir(), "AUDIT-02: ambiguous copies must survive the abort")
    require(not target_dir.exists(), "AUDIT-02: nothing may be restored/deleted on an ambiguous abort")
    shutil.rmtree(ambiguous_one)
    shutil.rmtree(ambiguous_two)
    no_transaction_leftovers()

    # 9y: AUDIT-14 - literal brackets and spaces in the game path must not be
    #     interpreted as wildcards by any transaction/reservation move.
    scenario("AUDIT-14 install/upgrade/uninstall under a bracketed+spaced game path")
    bracket_game = make_fake_game(inst_root / "Bracket [Fixture] Home")
    bracket_mods = bracket_game / "Chameleon" / "Binaries" / "Win64" / "ue4ss" / "Mods"
    bracket_target = bracket_mods / "SizeScoreMod"
    r_bracket_install = installer_call("-NoBuild", game=bracket_game)
    require_exit(r_bracket_install, 0, "AUDIT-14 bracket fresh install")
    require((bracket_target / "bin" / "SizeScoreHook.dll").is_file(), "AUDIT-14: bracket install DLL missing")
    bracket_cfg = "-- bracket user config\nreturn { max_multiplier = 3.3 }\n"
    (bracket_target / "Scripts" / "config.lua").write_text(bracket_cfg, encoding="utf-8")
    r_bracket_upgrade = installer_call("-NoBuild", game=bracket_game)
    require_exit(r_bracket_upgrade, 0, "AUDIT-14 bracket upgrade")
    require(
        (bracket_target / "Scripts" / "config.lua").read_text(encoding="utf-8") == bracket_cfg,
        "AUDIT-14: bracket upgrade must preserve config.lua",
    )
    r_bracket_uninstall = installer_call("-Uninstall", game=bracket_game)
    require_exit(r_bracket_uninstall, 0, "AUDIT-14 bracket uninstall")
    require(not bracket_target.exists(), "AUDIT-14: bracket uninstall must remove the target")
    bracket_backup = bracket_mods / "SizeScoreMod.config.lua.bak"
    require(
        bracket_backup.is_file() and bracket_backup.read_text(encoding="utf-8") == bracket_cfg,
        "AUDIT-14: bracket uninstall must preserve the custom config",
    )
    no_game_leftovers(bracket_game, "AUDIT-14 bracket")

    # 9z: AUDIT-14 - the mid-swap rollback path must also work with literal
    #     brackets in the game path.
    scenario("AUDIT-14 mid-swap rollback under a bracketed+spaced game path")
    require_exit(installer_call("-NoBuild", game=bracket_game), 0, "AUDIT-14 bracket rollback fixture install")
    (bracket_target / "Scripts" / "sentinel_old.txt").write_text("old_tree_marker", encoding="utf-8")
    bracket_marker = inst_root / "bracket_move_marker.txt"
    if bracket_marker.exists():
        bracket_marker.unlink()
    bracket_rollback_script = inst_root / "rollback_mock_bracket.ps1"
    bracket_rollback_script.write_text(
        "$global:SizeScoreMoveCount = 0\n"
        f"$global:SizeScoreMoveMarker = '{bracket_marker}'\n"
        "function Move-Item {\n"
        "    [CmdletBinding()]\n"
        "    param([string]$Path, [string]$Destination, [switch]$Force, [string]$LiteralPath)\n"
        "    $global:SizeScoreMoveCount++\n"
        "    [IO.File]::AppendAllText($global:SizeScoreMoveMarker, "
        "('MOVE' + $global:SizeScoreMoveCount + \"`n\"))\n"
        "    if ($global:SizeScoreMoveCount -eq 2) { throw 'Simulated mid-swap failure' }\n"
        "    $src = $LiteralPath\n"
        "    if (-not $src) { $src = $Path }\n"
        "    Microsoft.PowerShell.Management\\Move-Item -LiteralPath $src -Destination $Destination -Force:$Force -ErrorAction Stop\n"
        "}\n"
        f"& '{installer_path}' -GameDir '{bracket_game}' -NoBuild\n",
        encoding="utf-8",
    )
    r_bracket_rollback = run_proc(
        ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(bracket_rollback_script)],
        timeout=DEFAULT_TIMEOUT,
        what="bracket rollback scenario",
    )
    require(r_bracket_rollback.returncode != 0, "AUDIT-14: simulated bracket mid-swap failure must fail")
    require(bracket_marker.is_file(), "AUDIT-14: bracket rollback moves were not recorded")
    bracket_moves = [line.strip() for line in bracket_marker.read_text(encoding="utf-8").splitlines() if line.strip()]
    require(
        len(bracket_moves) >= 3 and bracket_moves[0] == "MOVE1" and bracket_moves[1] == "MOVE2" and bracket_moves[2] == "MOVE3",
        f"AUDIT-14: bracket rollback move sequence is wrong (moves={bracket_moves})",
    )
    combined_bracket_rb = r_bracket_rollback.stdout + "\n" + r_bracket_rollback.stderr
    require(
        "Rollback complete: previous installation restored to" in combined_bracket_rb,
        f"AUDIT-14: bracket rollback must restore the previous installation:\n{combined_bracket_rb}",
    )
    require(
        (bracket_target / "Scripts" / "sentinel_old.txt").read_text(encoding="utf-8") == "old_tree_marker",
        "AUDIT-14: bracket rollback must restore the old tree",
    )
    require_exit(installer_call("-Uninstall", game=bracket_game), 0, "AUDIT-14 bracket cleanup")
    no_game_leftovers(bracket_game, "AUDIT-14 bracket rollback")

    # 9aa: AUDIT-21 - editing build.bat and updating ONLY its manifest field must
    #      be rejected because the DLL still embeds the old build-script hash.
    scenario("AUDIT-21 build.bat edit + manifest-only update is rejected by the installer")
    cleanup_game_state(game_dir)
    require_exit(installer_call("-NoBuild"), 0, "AUDIT-21 fixture install")
    repo_copy21 = inst_root / "RepoCopy21"
    shutil.copytree(
        ROOT,
        repo_copy21,
        ignore=shutil.ignore_patterns(
            ".git", "graphify-out", "runtime", ".audit", ".agents", "__pycache__", "*.pyc", "*.tmp"
        ),
    )
    copied_build_script = repo_copy21 / "native" / "build.bat"
    copied_build_script.write_text(
        copied_build_script.read_text(encoding="utf-8", errors="replace")
        + "\nrem audit-21 install scenario: build.bat edit without rebuilding the DLL\n",
        encoding="utf-8",
    )
    edited_build_script_hash = normalized_text_sha256(copied_build_script)
    copied_manifest = repo_copy21 / "Mod" / "SizeScoreMod" / "bin" / "SizeScoreHook.sha256"
    require(copied_manifest.is_file(), "AUDIT-21: copied manifest is missing")
    manifest_lines = copied_manifest.read_text(encoding="utf-8").splitlines()
    require(
        any(line.startswith("build_script_sha256=") for line in manifest_lines),
        "AUDIT-21: copied manifest has no build_script_sha256 field",
    )
    copied_manifest.write_text(
        "\n".join(
            "build_script_sha256=" + edited_build_script_hash
            if line.startswith("build_script_sha256=")
            else line
            for line in manifest_lines
        )
        + "\n",
        encoding="utf-8",
    )
    target_dll_before_21 = hashlib.sha256((target_dir / "bin" / "SizeScoreHook.dll").read_bytes()).hexdigest()
    r_audit21 = installer_call("-NoBuild", script=repo_copy21 / "Install-SizeScoreMod.ps1")
    require(r_audit21.returncode != 0, "AUDIT-21: manifest-only build.bat update must be rejected under -NoBuild")
    combined21 = r_audit21.stdout + "\n" + r_audit21.stderr
    require("build_script" in combined21.lower(), f"AUDIT-21: rejection must mention build_script:\n{combined21}")
    target_dll_after_21 = hashlib.sha256((target_dir / "bin" / "SizeScoreHook.dll").read_bytes()).hexdigest()
    require(target_dll_after_21 == target_dll_before_21, "AUDIT-21: rejected install must not modify the target")
    no_transaction_leftovers()

    # 9ab: AUDIT-29 - a different process/session holding the cross-session lock
    #      must fail the operation with a clear message (never silently).
    scenario("AUDIT-29 cross-session lock blocks a concurrent operation with a clear error")
    cleanup_game_state(game_dir)
    require_exit(installer_call("-NoBuild"), 0, "AUDIT-29 lock fixture install")
    lock_path = mods_dir / LOCK_FILE_NAME
    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    kernel32.CreateFileW.argtypes = [
        ctypes.c_wchar_p,
        ctypes.c_uint32,
        ctypes.c_uint32,
        ctypes.c_void_p,
        ctypes.c_uint32,
        ctypes.c_uint32,
        ctypes.c_void_p,
    ]
    kernel32.CreateFileW.restype = ctypes.c_void_p
    kernel32.CloseHandle.argtypes = [ctypes.c_void_p]
    GENERIC_READ_WRITE = 0x80000000 | 0x40000000
    OPEN_ALWAYS = 4
    FILE_ATTRIBUTE_NORMAL = 0x80
    lock_handle = kernel32.CreateFileW(
        str(lock_path), GENERIC_READ_WRITE, 0, None, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, None
    )
    require(
        lock_handle not in (None, ctypes.c_void_p(-1).value),
        "AUDIT-29: could not acquire the test lock handle for the fixture",
    )
    try:
        r_lock = installer_call("-NoBuild")
        require(r_lock.returncode != 0, "AUDIT-29: a held cross-session lock must fail the operation")
        combined_lock = r_lock.stdout + "\n" + r_lock.stderr
        require("cross-session lock" in combined_lock, f"AUDIT-29: lock path/reason must be printed:\n{combined_lock}")
        require("already running" in combined_lock, f"AUDIT-29: clear in-progress reason missing:\n{combined_lock}")
        require(
            (target_dir / "bin" / "SizeScoreHook.dll").is_file(),
            "AUDIT-29: a lock rejection must leave the target untouched",
        )
    finally:
        kernel32.CloseHandle(lock_handle)
    require_exit(installer_call("-Uninstall"), 0, "AUDIT-29 cleanup uninstall")
    no_transaction_leftovers()

    # 9ac: AUDIT-29 - the staging tree is an immutable snapshot: a source file
    #      changed by a concurrent writer mid-copy must not change what is
    #      installed (the verified bytes win; no mixed tree).
    scenario("AUDIT-29 install snapshots verified inputs against a concurrent source change")
    cleanup_game_state(game_dir)
    repo_copy29 = inst_root / "RepoCopy29"
    shutil.copytree(
        ROOT,
        repo_copy29,
        ignore=shutil.ignore_patterns(
            ".git", "graphify-out", "runtime", ".audit", ".agents", "__pycache__", "*.pyc", "*.tmp"
        ),
    )
    race_source_main = repo_copy29 / "Mod" / "SizeScoreMod" / "Scripts" / "main.lua"
    race_original_hash = hashlib.sha256(race_source_main.read_bytes()).hexdigest()
    race_marker = inst_root / "audit29_race_marker.txt"
    if race_marker.exists():
        race_marker.unlink()
    race_script = inst_root / "race_mock_audit29.ps1"
    race_script.write_text(
        "$global:RaceFired = $false\n"
        f"$global:RaceMarkerPath = '{race_marker}'\n"
        "function Copy-Item {\n"
        "    [CmdletBinding()]\n"
        "    param([string]$LiteralPath, [string]$Destination, [switch]$Force)\n"
        "    Microsoft.PowerShell.Management\\Copy-Item -LiteralPath $LiteralPath -Destination $Destination "
        "-Force:$Force -ErrorAction Stop\n"
        "    if (-not $global:RaceFired -and $LiteralPath -like '*Scripts\\main.lua' -and "
        "($Destination -match '(?i)\\.SizeScoreMod\\.staging')) {\n"
        "        $global:RaceFired = $true\n"
        "        [IO.File]::AppendAllText($global:RaceMarkerPath, 'CORRUPTED-SOURCE' + \"`n\")\n"
        "        [IO.File]::AppendAllText($LiteralPath, \"`n-- simulated concurrent writer`n\")\n"
        "    }\n"
        "}\n"
        f"& '{repo_copy29 / 'Install-SizeScoreMod.ps1'}' -GameDir '{game_dir}' -NoBuild\n",
        encoding="utf-8",
    )
    r_race = run_proc(
        ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(race_script)],
        timeout=DEFAULT_TIMEOUT,
        what="AUDIT-29 concurrent-writer scenario",
    )
    require(race_marker.is_file(), "AUDIT-29: the simulated concurrent writer did not fire")
    require(
        r_race.returncode == 0,
        f"AUDIT-29: the install must succeed from the verified snapshot:\n{r_race.stdout}\n{r_race.stderr}",
    )
    installed_main = target_dir / "Scripts" / "main.lua"
    require(installed_main.is_file(), "AUDIT-29: installed main.lua is missing")
    require(
        hashlib.sha256(installed_main.read_bytes()).hexdigest() == race_original_hash,
        "AUDIT-29: a mid-copy source change must not alter the installed (snapshot) bytes",
    )
    require_exit(installer_call("-Uninstall"), 0, "AUDIT-29 race cleanup")
    no_transaction_leftovers()

    # 9ad: AUDIT-22 - a text file named like a loader proxy plus a missing game
    #      executable must be rejected, and no "verified" claim may be printed.
    scenario("AUDIT-22 text proxy + missing game exe is rejected without a verified claim")
    bad_game = make_fake_game(inst_root / "GameBadProxy", with_game_exe=False)
    bad_win64 = bad_game / "Chameleon" / "Binaries" / "Win64"
    (bad_win64 / "dwmapi.dll").write_text("this is not a PE loader proxy\n", encoding="utf-8")
    bad_target = bad_game / "Chameleon" / "Binaries" / "Win64" / "ue4ss" / "Mods" / "SizeScoreMod"
    r_bad_proxy_missing_exe = installer_call("-NoBuild", game=bad_game)
    require(r_bad_proxy_missing_exe.returncode != 0, "AUDIT-22: a missing game EXE must fail the install")
    combined_missing_exe = (r_bad_proxy_missing_exe.stdout + "\n" + r_bad_proxy_missing_exe.stderr)
    require(
        "game executable" in combined_missing_exe or "PenguinHotel-Win64-Shipping.exe" in combined_missing_exe,
        f"AUDIT-22: the missing-game-executable reason must be printed:\n{combined_missing_exe}",
    )
    require(
        "verified" not in combined_missing_exe.lower(),
        f"AUDIT-22: no 'verified' claim may be printed when the game EXE is missing:\n{combined_missing_exe}",
    )
    require(not bad_target.exists(), "AUDIT-22: nothing may be installed on a missing-game-EXE failure")
    (bad_win64 / "PenguinHotel-Win64-Shipping.exe").write_bytes(make_minimal_pe_bytes())
    r_bad_proxy_text = installer_call("-NoBuild", game=bad_game)
    require(r_bad_proxy_text.returncode != 0, "AUDIT-22: a text file named dwmapi.dll must fail the install")
    combined_text_proxy = (r_bad_proxy_text.stdout + "\n" + r_bad_proxy_text.stderr)
    require(
        "not a valid PE image" in combined_text_proxy,
        f"AUDIT-22: the proxy format reason must be printed:\n{combined_text_proxy}",
    )
    require(
        "verified" not in combined_text_proxy.lower(),
        f"AUDIT-22: no 'verified' claim may be printed for a text proxy:\n{combined_text_proxy}",
    )
    require(not bad_target.exists(), "AUDIT-22: nothing may be installed when the proxy is not a PE image")

    # 9ae: the running-game guard is scoped to the TARGET installation: a
    #      same-named game running from a DIFFERENT directory must not block
    #      installing into / uninstalling from this fixture GameDir.
    scenario("same-named game from a different directory does not block this GameDir")
    cleanup_game_state(game_dir)
    other_win64 = inst_root / "OtherInstall" / "Chameleon" / "Binaries" / "Win64"
    other_win64.mkdir(parents=True, exist_ok=True)
    other_game_exe = other_win64 / "PenguinHotel-Win64-Shipping.exe"
    shutil.copy2(Path(os.environ.get("SystemRoot", r"C:\Windows")) / "System32" / "cmd.exe", other_game_exe)
    other_proc = subprocess.Popen(
        [str(other_game_exe), "/c", "ping", "-n", "120", "127.0.0.1"],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
    )
    try:
        other_detected = False
        escaped_other_exe = str(other_game_exe).replace("'", "''")
        for _ in range(20):
            if ps_exit(
                "$p = Get-Process -Name 'PenguinHotel-Win64-Shipping' -ErrorAction SilentlyContinue | "
                f"Where-Object {{ $_.Path -ieq '{escaped_other_exe}' }}; "
                "if ($p) { exit 0 } else { exit 1 }"
            ) == 0:
                other_detected = True
                break
            time.sleep(0.5)
        require(other_detected, "Fake other-installation game process was not detected")
        r_other_install = installer_call("-NoBuild")
        require_exit(r_other_install, 0, "install while a same-named game runs from another directory")
        require_output(
            r_other_install,
            "DIFFERENT installation does not block",
            "scoped running-game guard message",
        )
        require(
            str(other_game_exe).lower() in (r_other_install.stdout + "\n" + r_other_install.stderr).lower(),
            "the scoped guard message must name the ignored process image path",
        )
        require(
            (target_dir / "bin" / "SizeScoreHook.dll").is_file(),
            "a same-named game from another directory must not prevent installation",
        )
        r_other_uninstall = installer_call("-Uninstall")
        require_exit(r_other_uninstall, 0, "uninstall while a same-named game runs from another directory")
        require(not target_dir.exists(), "uninstall must complete with a same-named game running elsewhere")
    finally:
        run_proc(
            ["taskkill", "/F", "/T", "/PID", str(other_proc.pid)],
            timeout=DEFAULT_TIMEOUT,
            what="taskkill other-installation fake game",
        )
        try:
            other_proc.wait(timeout=10)
        except Exception:  # noqa: BLE001
            try:
                other_proc.kill()
            except Exception:  # noqa: BLE001
                pass
    no_transaction_leftovers()

    # 9af: AUDIT-15 - the installer copies ONLY the supported distributable scripts.
    #      Local experiments, backups and hidden files in Scripts must never reach
    #      the game folder; the user's config.lua must still survive the upgrade.
    scenario("installer copies only supported scripts (no debug/backup/hidden files)")
    script_hygiene_game = make_fake_game(inst_root / "GameScriptHygiene")
    hygiene_win64 = script_hygiene_game / "Chameleon" / "Binaries" / "Win64"
    hygiene_mods = hygiene_win64 / "ue4ss" / "Mods"
    hygiene_target = hygiene_mods / "SizeScoreMod"
    hygiene_repo = inst_root / "RepoScriptHygiene"
    shutil.copytree(
        ROOT,
        hygiene_repo,
        ignore=shutil.ignore_patterns(
            ".git", "graphify-out", "runtime", ".audit", ".agents", "__pycache__", "*.pyc", "*.tmp"
        ),
    )
    hygiene_scripts = hygiene_repo / "Mod" / "SizeScoreMod" / "Scripts"
    (hygiene_scripts / "debug.lua").write_text("return { local_experiment = true }\n", encoding="utf-8")
    (hygiene_scripts / "config.lua.bak").write_text("return { max_multiplier = 9.9 }\n", encoding="utf-8")
    (hygiene_scripts / ".local_secret").write_text("hidden local file\n", encoding="utf-8")
    r_hygiene = installer_call(
        "-NoBuild",
        game=script_hygiene_game,
        script=hygiene_repo / "Install-SizeScoreMod.ps1",
    )
    require_exit(r_hygiene, 0, "AUDIT-15 install from a source tree with stray Scripts files")
    require((hygiene_target / "Scripts" / "main.lua").is_file(),
            "AUDIT-15: the supported main.lua must still be installed")
    require((hygiene_target / "Scripts" / "size_math.lua").is_file(),
            "AUDIT-15: the supported size_math.lua must still be installed")
    require((hygiene_target / "Scripts" / "config_defaults.lua").is_file(),
            "AUDIT-15: the supported config_defaults.lua must still be installed")
    require((hygiene_target / "Scripts" / "config.lua").is_file(),
            "AUDIT-15: the template config.lua must still be installed on a fresh install")
    for stray in ("debug.lua", "config.lua.bak", ".local_secret"):
        require(
            not (hygiene_target / "Scripts" / stray).exists(),
            f"AUDIT-15: stray source file '{stray}' must not be installed",
        )
    # Upgrade keeps the installed user config while still ignoring stray source files.
    hygiene_user_cfg = "-- user custom (hygiene)\nreturn { max_multiplier = 3.3 }\n"
    (hygiene_target / "Scripts" / "config.lua").write_text(hygiene_user_cfg, encoding="utf-8")
    r_hygiene_up = installer_call(
        "-NoBuild",
        game=script_hygiene_game,
        script=hygiene_repo / "Install-SizeScoreMod.ps1",
    )
    require_exit(r_hygiene_up, 0, "AUDIT-15 upgrade install")
    require(
        (hygiene_target / "Scripts" / "config.lua").read_text(encoding="utf-8") == hygiene_user_cfg,
        "AUDIT-15: the user config.lua is preserved across the upgrade",
    )
    for stray in ("debug.lua", "config.lua.bak", ".local_secret"):
        require(
            not (hygiene_target / "Scripts" / stray).exists(),
            f"AUDIT-15: stray source file '{stray}' must not appear on upgrade either",
        )

    require(
        scenario_count == INSTALLER_SCENARIOS_EXPECTED,
        f"Installer scenario count changed: {scenario_count} != expected {INSTALLER_SCENARIOS_EXPECTED}",
    )
    print(f"INSTALLER TESTS PASSED ({scenario_count} == {INSTALLER_SCENARIOS_EXPECTED} scenarios)")

# ---------------------------------------------------------------------------
# 10. Release packaging and build invariants (PROJECT_AUDIT 19,20,21,23,29,33).
#     release_checks.py works on temporary repo copies only: the whitelisted
#     package inventory, icon/README/TOML gates, DLL-embedded hash/version
#     markers, atomic build staging with previous-pair survival, and the
#     cross-session build lock. Exit code 2 means a required tool (tcli or
#     cl.exe) is missing, which is a fatal gate skip, not a silent pass.
# ---------------------------------------------------------------------------
release_checks_path = ROOT / "tests" / "release_checks.py"
require(release_checks_path.is_file(), f"Missing release checks at {release_checks_path}")


# AUDIT-22: the packaging gate must not be satisfiable by printing any number
# (including zero). The parsed count is compared with the exact expected value, so
# deleting a required scenario from release_checks.py turns this run red.
def release_check_count_gate(text: str, expected: int) -> bool:
    match = re.search(r"RELEASE CHECKS PASSED \((\d+)\)", text or "")
    return match is not None and int(match.group(1)) == expected


# Self-test the gate itself (same shape as the version-gate self-test).
require(
    release_check_count_gate(f"RELEASE CHECKS PASSED ({RELEASE_CHECKS_EXPECTED})", RELEASE_CHECKS_EXPECTED),
    "AUDIT-22: the release-check gate must accept the expected count",
)
require(
    not release_check_count_gate("RELEASE CHECKS PASSED (0)", RELEASE_CHECKS_EXPECTED),
    "AUDIT-22: the release-check gate must reject a fabricated zero count",
)
require(
    not release_check_count_gate(
        f"RELEASE CHECKS PASSED ({RELEASE_CHECKS_EXPECTED - 1})", RELEASE_CHECKS_EXPECTED
    ),
    "AUDIT-22: the release-check gate must reject a reduced count",
)
require(
    not release_check_count_gate("no summary line here", RELEASE_CHECKS_EXPECTED),
    "AUDIT-22: the release-check gate must reject a missing summary line",
)
print("RELEASE CHECK COUNT GATE SELF-TEST OK (exact count; zero, reduced and missing counts rejected)")

release_run = run_proc(
    [sys.executable, str(release_checks_path), "--root", str(ROOT)],
    timeout=TEST_TIMEOUT,
    what="release_checks.py",
)
print(release_run.stdout.strip())
if release_run.returncode == 2:
    FATAL_GATE_SKIPS.append("release packaging checks: required tool missing (tcli or cl.exe)")
elif release_run.returncode != 0:
    print(release_run.stderr, file=sys.stderr)
    raise RuntimeError(f"release_checks.py failed (exit {release_run.returncode})")
else:
    m_release = re.search(r"RELEASE CHECKS PASSED \((\d+)\)", release_run.stdout)
    release_seen = int(m_release.group(1)) if m_release else -1
    require(
        release_check_count_gate(release_run.stdout, RELEASE_CHECKS_EXPECTED),
        "release_checks.py did not report the expected 'RELEASE CHECKS PASSED "
        f"({RELEASE_CHECKS_EXPECTED})' count (got {release_seen})",
    )
    print(f"RELEASE CHECK COUNT OK ({release_seen} == {RELEASE_CHECKS_EXPECTED})")
    print("RELEASE PACKAGING CHECKS PASSED")

# ---------------------------------------------------------------------------
# 11. Final verdict & exit code (AUDIT_v3 CRIT-2).
#     The stale-DLL exit-3 verdict happens at the freshness gate (section 8),
#     because the installer integrity scenarios must not run against a stale
#     artifact. A clean run exits 0; environment-only optional skips exit 0 with
#     an explicit list; downgraded warnings / fatal gate skips exit 2.
# ---------------------------------------------------------------------------
if FATAL_GATE_SKIPS or SUMMARY_WARNINGS:
    print("")
    for warning in SUMMARY_WARNINGS:
        print("WARNING: " + warning)
    for skip in FATAL_GATE_SKIPS:
        print("FATAL GATE SKIP: " + skip)
    print(
        "TESTS NOT RELEASE-GRADE: "
        f"{len(FATAL_GATE_SKIPS)} fatal gate skip(s), {len(SUMMARY_WARNINGS)} downgrade warning(s)."
    )
    sys.exit(2)

if OPTIONAL_GATE_SKIPS:
    print("")
    for skip in OPTIONAL_GATE_SKIPS:
        print("OPTIONAL GATE SKIPPED: " + skip)
    print(
        f"PASSED WITH {len(OPTIONAL_GATE_SKIPS)} OPTIONAL GATE(S) SKIPPED: "
        + "; ".join(OPTIONAL_GATE_SKIPS)
    )
    sys.exit(0)

print("ALL PYTHON, LUA, INSTALLER, NATIVE C++ AND RELEASE-PACKAGING TESTS PASSED")
sys.exit(0)
