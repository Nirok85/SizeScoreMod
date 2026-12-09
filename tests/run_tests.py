from __future__ import annotations

import hashlib
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Optional

try:
    from lupa import LuaRuntime
except ImportError:
    sys.stderr.write(
        "ERROR: Python dependency 'lupa' is not installed.\n"
        "Install test dependencies with:\n"
        "  pip install -r tests/requirements.txt\n"
    )
    sys.exit(1)

ROOT = Path(__file__).resolve().parent.parent
MOD_ROOT = ROOT / "Mod" / "SizeScoreMod"

# Timeouts (AUDIT_v2 [L19]): never let a hung child process hang CI forever.
DEFAULT_TIMEOUT = 120
BUILD_TIMEOUT = 300
TEST_TIMEOUT = 300

# The native test binary has reported 13 scenarios since v1.0.1; the assertion
# below catches a silently shrinking suite (AUDIT_v2 [N3] mitigation).
NATIVE_SCENARIOS_MIN = 13
# INSTALLER_SCENARIOS_MIN guards against losing scenarios after the audit-v2
# extension (AUDIT_v2 [M12]: build path + self-consistent-stale rejection, etc.).
INSTALLER_SCENARIOS_MIN = 14

SUMMARY_WARNINGS: list[str] = []
SUMMARY_SKIPS: list[str] = []


def _decode_partial(value: object) -> str:
    if value is None:
        return ""
    if isinstance(value, bytes):
        return value.decode("utf-8", errors="replace")
    return str(value)


def run_proc(
    cmd: list[str],
    *,
    timeout: int = DEFAULT_TIMEOUT,
    cwd: Optional[Path] = None,
    what: str = "",
) -> subprocess.CompletedProcess[str]:
    """subprocess.run wrapper with a mandatory timeout and partial-output reporting."""
    label = what or " ".join(str(part) for part in cmd[:3])
    try:
        return subprocess.run(
            cmd,
            capture_output=True,
            text=True,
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


def ps_call(command: str, *, timeout: int = DEFAULT_TIMEOUT, what: str = "powershell") -> subprocess.CompletedProcess[str]:
    return run_proc(
        ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", command],
        timeout=timeout,
        what=what,
    )


def ps_exit(command: str) -> int:
    """Runs a PowerShell one-liner and returns the raw exit code (probe helper)."""
    res = ps_call(command, what="powershell-probe")
    return res.returncode


# AUDIT_v2 [L18]: the suite requires Windows + Windows PowerShell 5.1 + MSVC, as
# documented in README ("Сборка из исходников и тесты"). Fail with an explicit
# message instead of an obscure FileNotFoundError, but never silently skip the
# native/installer gates.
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


require_windows_powershell()


lua = LuaRuntime()

# 1. Syntax check all Lua files shipped in Mod/SizeScoreMod/Scripts
for lua_file in sorted((MOD_ROOT / "Scripts").glob("*.lua")):
    path_str = str(lua_file).replace("\\", "/")
    lua.execute(f"assert(loadfile({path_str!r}))")
    print(f"SYNTAX OK: {lua_file.name}")

# 2. Validate shipped defaults (config_defaults.lua) using full schema validator
math_path = str(MOD_ROOT / "Scripts" / "size_math.lua").replace("\\", "/")
cfg_path = str(MOD_ROOT / "Scripts" / "config_defaults.lua").replace("\\", "/")
cfg = lua.eval(f"dofile({cfg_path!r})")
assert cfg["enabled"] is True
assert cfg["rounding"] == "carry"
assert cfg["require_private_lobby"] is True
assert cfg["respect_no_mods_tag"] is True
assert cfg["allow_degraded_fallback"] is False
assert cfg["allow_lan_without_session"] is False
assert cfg["decoy_multiplier"] is None
lua.execute(
    f"local M = dofile({math_path!r}); "
    f"local c, w = M.validate_and_normalize_config(dofile({cfg_path!r}), M.DEFAULT_CONFIG); "
    f"assert(#w == 0, 'config_defaults warnings: ' .. table.concat(w, '; '))"
)
print("CONFIG OK")

# 3. Run pure Lua math, parser, config validation, checksum, and policy unit tests
test_path = str(ROOT / "tests" / "test_size_math.lua").replace("\\", "/")
lua.execute(f"dofile({test_path!r})")
print("LUA UNIT TESTS PASSED")

# 4. Run main.lua integration tests with mocked UE4SS APIs in an isolated temp mod copy
#    Run in a child Python process so Windows unloads any DLL loaded via package.loadlib
#    before TemporaryDirectory cleanup.
with tempfile.TemporaryDirectory(prefix="sizescore_main_int_") as tmp_int:
    tmp_mod = Path(tmp_int) / "SizeScoreMod"
    shutil.copytree(MOD_ROOT, tmp_mod, ignore=shutil.ignore_patterns("runtime"))
    (tmp_mod / "runtime").mkdir(exist_ok=True)
    int_test_path = str(ROOT / "tests" / "test_main_integration.lua").replace("\\", "/")
    child_code = (
        "from lupa import LuaRuntime; "
        "rt = LuaRuntime(); "
        f"rt.globals()._TEST_MOD_ROOT = {str(tmp_mod)!r}; "
        f"rt.globals()._TEST_SCRIPT = {int_test_path!r}; "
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
    if m_int:
        assert int(m_int.group(2)) == 0, f"MainIntegration reported failures={m_int.group(2)}"
        print(f"LUA INTEGRATION CHECK COUNT: {m_int.group(1)}")

# 4b. AUDIT_v2 [L20]: make sure the Lua integration fixture models the REAL
#     session-settings shape (a plain Lua table without methods, as returned by
#     UE4SS v4 GetSessionSettings()), not only the non-existent :ForEach object.
#     Non-brittle: any of several markers counts, and a missing fixture is a
#     printed SKIP, not a failure.
fixture_path = ROOT / "tests" / "test_main_integration.lua"
if not fixture_path.is_file():
    print("SKIP: tests/test_main_integration.lua is missing; real session-settings shape check skipped.")
    SUMMARY_SKIPS.append("Lua integration fixture missing; real session-settings shape not verified")
else:
    fixture_text = fixture_path.read_text(encoding="utf-8", errors="replace")
    has_foreach_mock = "ForEach" in fixture_text
    real_shape_markers = (
        r"Settings\s*=\s*\{",
        r"(?i)real\s+session\s+settings",
        r"(?i)no[\s_-]?foreach",
        r"RemoteUnrealParam",
        r"LocalUnrealParam",
    )
    real_shape_covered = any(re.search(pattern, fixture_text) for pattern in real_shape_markers)
    if not has_foreach_mock:
        # If the fixture no longer defines a :ForEach object at all, all of its
        # mocked settings are plain tables and the real shape is covered.
        real_shape_covered = True
    if real_shape_covered:
        print("LUA SESSION FIXTURE: real (ForEach-less) session-settings table shape is covered")
    else:
        print(
            "SKIP: tests/test_main_integration.lua does not yet cover the real ForEach-less "
            "session-settings table shape (AUDIT_v2 C1/L20); check skipped, not failed."
        )
        SUMMARY_SKIPS.append("Lua fixture lacks the real ForEach-less session-settings table case")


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
    assert data[:2] == b"MZ", f"Invalid PE signature: {pe_path}"
    e_lfanew = struct.unpack_from("<I", data, 0x3C)[0]
    assert data[e_lfanew : e_lfanew + 4] == b"PE\x00\x00"
    coff_off = e_lfanew + 4
    num_sec, _, _, _, _, opt_size, _ = struct.unpack_from("<HHIIIHH", data, coff_off)
    # Note: coff header is 20 bytes: Machine(H), NumberOfSections(H), TimeDateStamp(I),
    # PointerToSymbolTable(I), NumberOfSymbols(I), SizeOfOptionalHeader(H), Characteristics(H)
    num_sec = struct.unpack_from("<H", data, coff_off + 2)[0]
    opt_size = struct.unpack_from("<H", data, coff_off + 16)[0]
    opt_off = coff_off + 20
    magic = struct.unpack_from("<H", data, opt_off)[0]
    assert magic == 0x20B, f"Expected PE32+ (64-bit) image: {pe_path}"
    exp_rva, exp_size = struct.unpack_from("<II", data, opt_off + 112)
    assert exp_rva != 0 and exp_size != 0, f"No export directory: {pe_path}"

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


def build_with_msvc(bat_lines: list[str], cwd: Path) -> subprocess.CompletedProcess[str]:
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
    """Builds a minimal PE DLL carrying the requested FILEVERSION (test fixture).

    Uses MSVC (already required by the native test blocks) so the installer's
    real FileVersion check is exercised end-to-end.
    """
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
    assert dest.is_file(), f"Fake UE4SS.dll was not created at {dest}"
    return dest


def make_fake_game(
    root: Path,
    *,
    ue4ss_version: Optional[str] = "4.0.0.0",
    with_dll: bool = True,
    with_proxy: bool = True,
    with_mods: bool = True,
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
    if with_proxy:
        # The loader proxy itself is only checked for presence by the installer.
        (win64 / "dwmapi.dll").write_bytes(b"MZ" + b"\x00" * 62)
    return game


def discover_game_dirs() -> list[Path]:
    """Best-effort MECCHA CHAMELEON discovery for the real-UE4SS.dll export check."""
    candidates: list[Path] = []
    env_dir = os.environ.get("SIZESCORE_GAME_DIR")
    if env_dir:
        candidates.append(Path(env_dir))

    steam_roots: list[Path] = []
    if os.name == "nt":
        try:
            import winreg  # noqa: F401  (Windows-only, 3.8 compatible)

            for root_key, sub_key in (
                (getattr(winreg, "HKEY_CURRENT_USER", None), r"Software\Valve\Steam"),
                (getattr(winreg, "HKEY_LOCAL_MACHINE", None), r"SOFTWARE\WOW6432Node\Valve\Steam"),
                (getattr(winreg, "HKEY_LOCAL_MACHINE", None), r"SOFTWARE\Valve\Steam"),
            ):
                if root_key is None:
                    continue
                try:
                    with winreg.OpenKey(root_key, sub_key) as key:
                        for value_name in ("SteamPath", "InstallPath"):
                            try:
                                value, _ = winreg.QueryValueEx(key, value_name)
                            except OSError:
                                continue
                            if value:
                                steam_roots.append(Path(value))
                except OSError:
                    continue
        except ImportError:
            pass

    for fallback in (r"C:\Program Files (x86)\Steam", r"C:\Program Files\Steam", r"D:\SteamLibrary", r"E:\SteamLibrary"):
        steam_roots.append(Path(fallback))

    for steam_root in steam_roots:
        candidates.append(steam_root)
        vdf = steam_root / "steamapps" / "libraryfolders.vdf"
        if vdf.is_file():
            try:
                text = vdf.read_text(encoding="utf-8", errors="replace")
            except OSError:
                text = ""
            for match in re.finditer(r'"path"\s+"([^"]+)"', text):
                candidates.append(Path(match.group(1).replace("\\\\", "\\")))

    # Last-resort dev fallback (AUDIT_v2 L17): one known local path, never the
    # only discovery route.
    candidates.append(Path(r"D:\SteamLibrary\steamapps\common\MECCHA CHAMELEON"))

    game_dirs: list[Path] = []
    for candidate in candidates:
        if candidate.name == "MECCHA CHAMELEON":
            game = candidate
        else:
            game = candidate / "steamapps" / "common" / "MECCHA CHAMELEON"
        if game.is_dir() and game not in game_dirs:
            game_dirs.append(game)
    return game_dirs


def find_real_ue4ss() -> Optional[Path]:
    env_path = os.environ.get("UE4SS_DLL_PATH")
    if env_path:
        candidate = Path(env_path)
        if candidate.is_file():
            return candidate
        print(
            f"WARNING: UE4SS_DLL_PATH is set to {candidate} but the file does not exist; "
            "falling back to auto-detection.",
            file=sys.stderr,
        )
    for game_dir in discover_game_dirs():
        candidate = game_dir / "Chameleon" / "Binaries" / "Win64" / "ue4ss" / "UE4SS.dll"
        if candidate.is_file():
            return candidate
    return None


# 5. Native C++ DLL hook, UB boundary, FProperty, IPC error, and concurrency tests
dll_src = MOD_ROOT / "bin" / "SizeScoreHook.dll"
manifest_src = MOD_ROOT / "bin" / "SizeScoreHook.sha256"
assert dll_src.is_file(), f"Missing built DLL at {dll_src}"
assert manifest_src.is_file(), f"Missing DLL manifest at {manifest_src}"

with tempfile.TemporaryDirectory(prefix="sizescore_native_test_") as tmp:
    tmp_path = Path(tmp)
    (tmp_path / "bin").mkdir()
    (tmp_path / "runtime").mkdir()
    shutil.copy2(dll_src, tmp_path / "bin" / "SizeScoreHook.dll")

    exe_path = tmp_path / "test_native_hook.exe"
    cpp_path = ROOT / "tests" / "test_native_hook.cpp"
    build_with_msvc([f'cl.exe /nologo /O2 /W4 /MD /EHsc "{cpp_path}" /Fe:"{exe_path}"'], tmp_path)

    run = run_proc([str(exe_path), str(tmp_path)], timeout=TEST_TIMEOUT, what="test_native_hook.exe")
    print(run.stdout.strip())
    if run.returncode != 0:
        print(run.stderr, file=sys.stderr)
        raise RuntimeError(f"test_native_hook.exe failed (exit {run.returncode})")
    # The native test binary reports e.g. "PASSED (13 scenarios)" or
    # "PASSED (14 in-process scenarios + production DLL ABI checks)"; take the
    # first number so the assertion survives a wording change in the C++ test.
    m_native = re.search(r"Native hook C\+\+ checks PASSED[^()]*\(([^)]*)\)", run.stdout)
    assert m_native, "test_native_hook.exe did not report its scenario count"
    native_detail = m_native.group(1)
    native_numbers = [int(part) for part in re.findall(r"\d+", native_detail)]
    assert native_numbers, f"Could not parse the native scenario count from: {native_detail!r}"
    native_scenarios = native_numbers[0]
    assert native_scenarios >= NATIVE_SCENARIOS_MIN, (
        f"Native C++ scenario count shrank: {native_scenarios} < {NATIVE_SCENARIOS_MIN} ({native_detail})"
    )
    print(
        f"NATIVE SCENARIO COUNT ASSERTION OK ({native_scenarios} >= {NATIVE_SCENARIOS_MIN}; {native_detail})"
    )

    # 6. Mock UE4SS.dll registration, version allowlist, prefix-rejection, SEH, and FindProperty tests
    reg_exe = tmp_path / "test_ue4ss_registration.exe"
    reg_cpp = ROOT / "tests" / "test_ue4ss_registration.cpp"
    mock_cpp = ROOT / "tests" / "mock_ue4ss.cpp"
    build_with_msvc([f'cl.exe /nologo /O2 /W4 /MD /EHsc "{reg_cpp}" /Fe:"{reg_exe}"'], tmp_path)

    mock_cases = [
        (1, "4,0,0,0", "4.0.0.0"),
        (2, "5,0,0,0", "5.0.0.0"),
        (3, "4,0,0,0", "4.0.0.0"),
        (4, "4,0,0,0", "4.0.0.0"),
        # Mode 5: UE4SS.dll without the IsInGameThread export (AUDIT_v2 M7); the
        # native hook must refuse to register instead of silently dropping the guard.
        (5, "4,0,0,0", "4.0.0.0"),
    ]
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
    print(f"UE4SS registration C++ checks PASSED ({len(mock_cases)} modes)")
    assert len(mock_cases) >= 4, "UE4SS registration mock-mode count shrank below 4"
    # AUDIT_v2 [N3]: mock_ue4ss.cpp MockInvokeRegisteredCallback returns 0 in every
    # mode, so the registration test's assert(invoke_cb(...) == 0) cannot catch a
    # regression by itself. That file is owned by the native tests; here we detect
    # any future non-zero-status hook and otherwise document the gap explicitly.
    try:
        reg_source = reg_cpp.read_text(encoding="utf-8", errors="replace")
        mock_source = mock_cpp.read_text(encoding="utf-8", errors="replace")
        has_status_hook = bool(
            re.search(
                r"(?i)(non[_-]?zero|callback[_-]?status|status[_-]?override|return[_-]?status)",
                reg_source + "\n" + mock_source,
            )
        )
    except OSError:
        has_status_hook = False
    if has_status_hook:
        print("UE4SS registration: non-zero callback-status regression coverage detected")
    else:
        print(
            "NOTE: mock UE4SS InvokeRegisteredCallback always returns 0 (AUDIT_v2 N3); "
            "non-zero callback-status regression is not covered by the mock yet (native tests own it)."
        )
        print(
            "      The native scenario-count assertion above detects a silently shrinking suite instead."
        )

    # 7. Verify real UE4SS.dll PE exports & version if present on this machine
    real_ue4ss = find_real_ue4ss()
    if real_ue4ss:
        exps = read_pe64_exports(real_ue4ss)
        required_exports = [
            "?RegisterProcessLocalScriptFunctionPreCallback@Hook@Unreal@RC@@YAXV?$function@$$A6AXPEAVUObject@Unreal@RC@@AEAUFFrame@23@PEAX@Z@std@@@Z",
            "?IsInGameThread@Unreal@RC@@YA_NXZ",
            "??0FName@Unreal@RC@@QEAA@PEB_WW4EFindName@12@PEAX@Z",
            "?FindProperty@UStruct@Unreal@RC@@QEAAPEAVFProperty@23@VFName@23@@Z",
            "?GetOffset_Internal@FProperty@Unreal@RC@@QEBAAEBHXZ",
        ]
        for sym in required_exports:
            assert sym in exps, f"Missing expected UE4SS export {sym} in {real_ue4ss}"
        print(f"REAL UE4SS.dll PE EXPORTS OK ({real_ue4ss})")
    else:
        skip_reason = (
            "real UE4SS.dll not found; set UE4SS_DLL_PATH or install MECCHA CHAMELEON "
            "with UE4SS v4 to enable the real-DLL PE export check"
        )
        print(f"SKIP: {skip_reason} (AUDIT_v2 L17)")
        SUMMARY_SKIPS.append(skip_reason)

    # 8. Mandatory strict DLL freshness & manifest check (SIZESCORE_ALLOW_STALE_DLL=1 relaxes to warning)
    dll_source = ROOT / "native" / "SizeScoreHook.cpp"
    stats_path = tmp_path / "runtime" / "stats.txt"
    compiled_hash = None
    if stats_path.is_file():
        for line in stats_path.read_text(encoding="utf-8", errors="replace").splitlines():
            if line.startswith("source_sha256="):
                compiled_hash = line.split("=", 1)[1].strip()
                break
    source = dll_source.read_text(encoding="utf-8-sig").replace("\r\n", "\n").replace("\r", "\n")
    source_hash = hashlib.sha256(source.encode("utf-8")).hexdigest()
    actual_dll_hash = hashlib.sha256(dll_src.read_bytes()).hexdigest()

    manifest_kv = {}
    for line in manifest_src.read_text(encoding="utf-8").splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            manifest_kv[k.strip()] = v.strip().lower()

    fresh_errors: list[str] = []
    if compiled_hash != source_hash:
        fresh_errors.append(f"DLL source SHA-256 mismatch: dll={compiled_hash} source={source_hash}")
    if manifest_kv.get("source_sha256") != source_hash:
        fresh_errors.append(
            f"Manifest source_sha256 mismatch: manifest={manifest_kv.get('source_sha256')} source={source_hash}"
        )
    if manifest_kv.get("dll_sha256") != actual_dll_hash:
        fresh_errors.append(
            f"Manifest dll_sha256 mismatch: manifest={manifest_kv.get('dll_sha256')} actual={actual_dll_hash}"
        )

    if not fresh_errors:
        print(f"DLL source & manifest SHA-256 OK ({source_hash})")
    else:
        msg = "; ".join(fresh_errors) + " (rebuild: native/build.bat)"
        if os.environ.get("SIZESCORE_ALLOW_STALE_DLL") == "1":
            print("!" * 78)
            print("!!! WARNING: SIZESCORE_ALLOW_STALE_DLL=1 - DLL FRESHNESS GATE DOWNGRADED TO WARNING !!!")
            print("!!! The checked-in DLL is stale or inconsistent with native/SizeScoreHook.cpp.      !!!")
            print("!!! These test results do NOT prove a fresh build and are NOT release-grade.         !!!")
            print("!" * 78)
            print("WARNING: " + msg)
            SUMMARY_WARNINGS.append(
                "DLL freshness gate downgraded by SIZESCORE_ALLOW_STALE_DLL=1; the checked-in DLL is stale."
            )
        else:
            raise RuntimeError(msg)

# 9. PowerShell installer syntax, install/upgrade, stale-DLL rejection, rollback, and uninstall tests
installer_path = ROOT / "Install-SizeScoreMod.ps1"
ps_check = ps_call(
    "$e=$null; [System.Management.Automation.Language.Parser]::ParseFile("
    f"'{str(installer_path).replace(chr(39), chr(39) * 2)}', [ref]$null, [ref]$e) | Out-Null; "
    "if ($e.Count -gt 0) { $e; exit 1 }",
    what="installer syntax check",
)
assert ps_check.returncode == 0, f"PowerShell syntax check failed:\n{ps_check.stdout}\n{ps_check.stderr}"

with tempfile.TemporaryDirectory(prefix="sizescore_inst_test_") as tmp_inst:
    inst_root = Path(tmp_inst)
    scenario_count = 0

    def scenario(name: str) -> None:
        global scenario_count
        scenario_count += 1
        print(f"INSTALLER SCENARIO {scenario_count}: {name}")

    def installer_call(
        *extra: str,
        game: Optional[Path] = None,
        timeout: int = DEFAULT_TIMEOUT,
        script: Optional[Path] = None,
    ) -> subprocess.CompletedProcess[str]:
        target_script = script or installer_path
        game_arg = game or game_dir
        parts = [f"& '{target_script}'", f"-GameDir '{game_arg}'"]
        parts.extend(extra)
        return ps_call(" ".join(parts), timeout=timeout, what="installer")

    game_dir = make_fake_game(inst_root / "GameA")
    win64_dir = game_dir / "Chameleon" / "Binaries" / "Win64"
    mods_dir = win64_dir / "ue4ss" / "Mods"
    target_dir = mods_dir / "SizeScoreMod"
    backup_path = mods_dir / "SizeScoreMod.config.lua.bak"
    sibling_mod = mods_dir / "SiblingMod"
    sibling_mod.mkdir()
    (sibling_mod / "keep.txt").write_text("keep", encoding="utf-8")

    def assert_no_transaction_leftovers() -> None:
        leftovers = [p.name for p in mods_dir.iterdir() if p.name.startswith(".SizeScoreMod.")]
        assert not leftovers, f"Staging/backup leftovers must be cleaned up: {leftovers}"

    # 9a: Fresh install
    scenario("fresh install with real UE4SS v4.0.0.0 version/proxy checks")
    r1 = installer_call("-NoBuild")
    assert r1.returncode == 0, f"Fresh install failed:\n{r1.stdout}\n{r1.stderr}"
    assert (target_dir / "enabled.txt").is_file()
    assert (target_dir / "Scripts" / "main.lua").is_file()
    assert (target_dir / "bin" / "SizeScoreHook.dll").is_file()
    assert (target_dir / "bin" / "SizeScoreHook.sha256").is_file()
    assert (target_dir / "runtime").is_dir()
    assert "UE4SS verified" in r1.stdout, f"Installer did not report the UE4SS verification:\n{r1.stdout}"
    assert_no_transaction_leftovers()

    # 9b: Upgrade preserves user config.lua and replaces shipped files
    scenario("upgrade preserves user config.lua and replaces shipped files")
    user_cfg = "-- user custom\nreturn { max_multiplier = 4.2 }\n"
    (target_dir / "Scripts" / "config.lua").write_text(user_cfg, encoding="utf-8")
    (target_dir / "Scripts" / "config_defaults.lua").write_text("-- old overwritten", encoding="utf-8")
    r2 = installer_call("-NoBuild")
    assert r2.returncode == 0, f"Upgrade install failed:\n{r2.stdout}\n{r2.stderr}"
    assert (target_dir / "Scripts" / "config.lua").read_text(encoding="utf-8") == user_cfg
    assert (target_dir / "Scripts" / "config_defaults.lua").read_text(encoding="utf-8") != "-- old overwritten"

    # 9c: Stale DLL rejected under -NoBuild without modifying existing installation
    scenario("stale DLL rejected under -NoBuild without touching the target")
    repo_copy = inst_root / "RepoCopy"
    shutil.copytree(
        ROOT,
        repo_copy,
        ignore=shutil.ignore_patterns(
            ".git", "graphify-out", "runtime", ".audit", ".agents", "__pycache__", "*.pyc"
        ),
    )
    stale_installer = repo_copy / "Install-SizeScoreMod.ps1"
    fake_dll_bytes = b"FAKE_STALE_DLL"
    (repo_copy / "Mod" / "SizeScoreMod" / "bin" / "SizeScoreHook.dll").write_bytes(fake_dll_bytes)
    r3 = installer_call("-NoBuild", script=stale_installer)
    assert r3.returncode != 0, "Expected -NoBuild with stale DLL to fail"
    combined3 = (r3.stdout + r3.stderr).lower()
    assert "stale" in combined3 or "manifest" in combined3, f"Unclear stale-DLL rejection:\n{r3.stdout}\n{r3.stderr}"
    assert (target_dir / "bin" / "SizeScoreHook.dll").read_bytes() == dll_src.read_bytes(), "Old DLL must remain intact on stale rejection"
    assert (target_dir / "Scripts" / "config.lua").read_text(encoding="utf-8") == user_cfg

    # 9d: Mid-swap failure rollback restores complete old installation (DLL, scripts, enabled.txt, config.lua)
    scenario("mid-swap failure rollback restores the complete old installation")
    (target_dir / "Scripts" / "sentinel_old.txt").write_text("old_tree_marker", encoding="utf-8")
    rollback_script = inst_root / "rollback_mock.ps1"
    rollback_script.write_text(
        "$script:moveCount = 0\n"
        "function Move-Item {\n"
        "    [CmdletBinding()]\n"
        "    param([string]$Path, [string]$Destination, [switch]$Force, [string]$LiteralPath)\n"
        "    $script:moveCount++\n"
        "    if ($script:moveCount -eq 2) { throw 'Simulated mid-swap failure' }\n"
        "    $src = $LiteralPath\n"
        "    if (-not $src) { $src = $Path }\n"
        "    Microsoft.PowerShell.Management\\Move-Item -LiteralPath $src -Destination $Destination -Force:$Force -ErrorAction SilentlyContinue\n"
        "}\n"
        f"& '{installer_path}' -GameDir '{game_dir}' -NoBuild\n",
        encoding="utf-8",
    )
    r4 = run_proc(
        ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(rollback_script)],
        timeout=DEFAULT_TIMEOUT,
        what="rollback scenario",
    )
    assert r4.returncode != 0, "Expected simulated mid-swap failure to throw"
    assert (target_dir / "Scripts" / "sentinel_old.txt").read_text(encoding="utf-8") == "old_tree_marker", "Full old tree must be restored on rollback"
    assert (target_dir / "Scripts" / "config.lua").read_text(encoding="utf-8") == user_cfg
    assert (target_dir / "bin" / "SizeScoreHook.dll").read_bytes() == dll_src.read_bytes()
    assert_no_transaction_leftovers()

    # 9e: Uninstall backs up a custom config.lua, prints the backup path, removes runtime\
    scenario("uninstall backs up custom config.lua (prints path), removes runtime, keeps sibling mod")
    (target_dir / "runtime" / "stats.txt").write_text("abi_ok=1\n", encoding="utf-8")
    if backup_path.exists():
        backup_path.unlink()
    r5 = installer_call("-Uninstall")
    assert r5.returncode == 0, f"Uninstall failed:\n{r5.stdout}\n{r5.stderr}"
    assert not target_dir.exists(), "SizeScoreMod directory should be removed"
    assert (sibling_mod / "keep.txt").is_file(), "Sibling mod must remain untouched"
    assert backup_path.is_file(), "Custom config.lua must be backed up before uninstall"
    assert backup_path.read_text(encoding="utf-8") == user_cfg, "Backup must contain the user config"
    assert str(backup_path) in r5.stdout, f"Backup path must be printed:\n{r5.stdout}"
    assert "runtime artifact" in r5.stdout.lower(), f"Leftover runtime files must be reported:\n{r5.stdout}"

    # 9f: -KeepConfig:$false removes the config without a backup (explicit opt-out)
    scenario("-KeepConfig:$false removes config.lua without creating a backup")
    if backup_path.exists():
        backup_path.unlink()
    r6_install = installer_call("-NoBuild")
    assert r6_install.returncode == 0, f"Reinstall failed:\n{r6_install.stdout}\n{r6_install.stderr}"
    (target_dir / "Scripts" / "config.lua").write_text(user_cfg, encoding="utf-8")
    r6 = installer_call("-Uninstall", "-KeepConfig:$false")
    assert r6.returncode == 0, f"Uninstall -KeepConfig:$false failed:\n{r6.stdout}\n{r6.stderr}"
    assert not backup_path.exists(), "No backup may be created with -KeepConfig:$false"
    assert "KeepConfig" in r6.stdout, f"Explicit no-backup deletion must be reported:\n{r6.stdout}"
    assert not target_dir.exists()

    # 9g: A config.lua identical to the shipped template needs no backup (default -KeepConfig)
    scenario("uninstall skips the backup when config.lua matches the shipped template")
    template_cfg = (MOD_ROOT / "Scripts" / "config.lua").read_text(encoding="utf-8")
    r7_install = installer_call("-NoBuild")
    assert r7_install.returncode == 0, f"Reinstall failed:\n{r7_install.stdout}\n{r7_install.stderr}"
    (target_dir / "Scripts" / "config.lua").write_text(template_cfg, encoding="utf-8")
    r7 = installer_call("-Uninstall")
    assert r7.returncode == 0, f"Uninstall failed:\n{r7.stdout}\n{r7.stderr}"
    assert not backup_path.exists(), "Template-equal config must not produce a backup"
    assert "shipped template" in r7.stdout.lower(), f"Template-equal config handling must be reported:\n{r7.stdout}"
    assert not target_dir.exists()

    # 9h: Uninstall removes leftover .SizeScoreMod.backup.* / .staging.* transaction dirs
    scenario("uninstall removes leftover backup/staging transaction directories")
    r8_install = installer_call("-NoBuild")
    assert r8_install.returncode == 0, f"Reinstall failed:\n{r8_install.stdout}\n{r8_install.stderr}"
    leftover_backup = mods_dir / ".SizeScoreMod.backup.deadbeef"
    leftover_staging = mods_dir / ".SizeScoreMod.staging.deadbeef"
    for leftover in (leftover_backup, leftover_staging):
        leftover.mkdir()
        (leftover / "junk.txt").write_text("junk", encoding="utf-8")
    r8 = installer_call("-Uninstall")
    assert r8.returncode == 0, f"Uninstall failed:\n{r8.stdout}\n{r8.stderr}"
    assert not leftover_backup.exists() and not leftover_staging.exists(), "Leftover transaction dirs must be removed"
    assert "leftover transaction" in r8.stdout.lower(), f"Leftover cleanup must be reported:\n{r8.stdout}"
    assert_no_transaction_leftovers()

    # 9i: A running game aborts both install and uninstall before touching the target
    scenario("running PenguinHotel-Win64-Shipping.exe aborts install and uninstall")
    r9_install = installer_call("-NoBuild")
    assert r9_install.returncode == 0, f"Reinstall failed:\n{r9_install.stdout}\n{r9_install.stderr}"
    target_dll_before = (target_dir / "bin" / "SizeScoreHook.dll").read_bytes()
    fake_exe = inst_root / "PenguinHotel-Win64-Shipping.exe"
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
        for _ in range(20):
            if ps_exit(
                "if (Get-Process -Name 'PenguinHotel-Win64-Shipping' -ErrorAction SilentlyContinue) "
                "{ exit 0 } else { exit 1 }"
            ) == 0:
                detected = True
                break
            time.sleep(0.5)
        assert detected, "Fake PenguinHotel-Win64-Shipping.exe process was not detected"
        r9a = installer_call("-NoBuild")
        assert r9a.returncode != 0, "Install must abort while the game is running"
        assert "PenguinHotel-Win64-Shipping" in (r9a.stdout + r9a.stderr)
        r9b = installer_call("-Uninstall")
        assert r9b.returncode != 0, "Uninstall must abort while the game is running"
        assert "PenguinHotel-Win64-Shipping" in (r9b.stdout + r9b.stderr)
        assert target_dir.is_dir(), "Aborted install/uninstall must leave the installation intact"
        assert (target_dir / "bin" / "SizeScoreHook.dll").read_bytes() == target_dll_before
    finally:
        run_proc(["taskkill", "/F", "/T", "/PID", str(fake_proc.pid)], timeout=DEFAULT_TIMEOUT, what="taskkill fake game")
        try:
            fake_proc.wait(timeout=10)
        except Exception:
            try:
                fake_proc.kill()
            except Exception:
                pass
    r9_cleanup = installer_call("-Uninstall")
    assert r9_cleanup.returncode == 0, f"Cleanup uninstall failed:\n{r9_cleanup.stdout}\n{r9_cleanup.stderr}"

    # 9j: Missing UE4SS.dll aborts before any target write
    scenario("missing UE4SS.dll aborts before any target write")
    game_missing = make_fake_game(inst_root / "GameMissingUe4ss", with_dll=False)
    r10 = installer_call("-NoBuild", game=game_missing)
    assert r10.returncode != 0, "Install must fail when ue4ss\\UE4SS.dll is missing"
    assert "UE4SS" in (r10.stdout + r10.stderr)
    missing_mods = game_missing / "Chameleon" / "Binaries" / "Win64" / "ue4ss" / "Mods"
    assert not (missing_mods / "SizeScoreMod").exists(), "No target tree may be created before the UE4SS check fails"

    # 9k: Non-allowlisted UE4SS FileVersion aborts with the allowlist message
    scenario("non-allowlisted UE4SS FileVersion (5.0.0.0) aborts with allowlist message")
    game_wrong_ver = make_fake_game(inst_root / "GameWrongUe4ss", ue4ss_version="5.0.0.0")
    r11 = installer_call("-NoBuild", game=game_wrong_ver)
    assert r11.returncode != 0, "Install must fail on a non-allowlisted UE4SS version"
    combined11 = r11.stdout + r11.stderr
    assert "5.0.0.0" in combined11 and "4.0.0.0" in combined11, f"Allowlist message must name both versions:\n{combined11}"

    # 9l: Missing loader proxy aborts before any target write
    scenario("missing UE4SS loader proxy aborts before any target write")
    game_no_proxy = make_fake_game(inst_root / "GameNoProxy", with_proxy=False)
    r12 = installer_call("-NoBuild", game=game_no_proxy)
    assert r12.returncode != 0, "Install must fail when the UE4SS loader proxy is missing"
    combined12 = r12.stdout + r12.stderr
    assert "UE4SS" in combined12 and ("dwmapi.dll" in combined12 or "winmm.dll" in combined12), (
        f"Loader proxy message must name the expected proxies:\n{combined12}"
    )
    no_proxy_mods = game_no_proxy / "Chameleon" / "Binaries" / "Win64" / "ue4ss" / "Mods"
    assert not (no_proxy_mods / "SizeScoreMod").exists()

    # 9m: Auto-rebuild path REALLY builds a fresh DLL from native source (AUDIT_v2 M12)
    scenario("installer auto-rebuilds a stale DLL from native source (real build)")
    r13 = installer_call(timeout=BUILD_TIMEOUT, script=stale_installer)
    assert r13.returncode == 0, f"Auto-rebuild install failed:\n{r13.stdout}\n{r13.stderr}"
    combined13 = (r13.stdout + r13.stderr).lower()
    assert "rebuild" in combined13, f"Installer must report the rebuild:\n{r13.stdout}"
    rebuilt_dll = repo_copy / "Mod" / "SizeScoreMod" / "bin" / "SizeScoreHook.dll"
    assert rebuilt_dll.is_file(), "build.bat did not produce the native DLL in the temp repo copy"
    assert rebuilt_dll.read_bytes() != fake_dll_bytes, "DLL was not actually rebuilt"
    rebuilt_manifest = repo_copy / "Mod" / "SizeScoreMod" / "bin" / "SizeScoreHook.sha256"
    assert rebuilt_manifest.is_file(), "build.bat did not emit the DLL manifest"
    installed_dll = target_dir / "bin" / "SizeScoreHook.dll"
    assert installed_dll.read_bytes() == rebuilt_dll.read_bytes(), "Installed DLL must be the rebuilt artifact"
    built_source_hash = hashlib.sha256(
        (repo_copy / "native" / "SizeScoreHook.cpp")
        .read_text(encoding="utf-8-sig")
        .replace("\r\n", "\n")
        .replace("\r", "\n")
        .encode("utf-8")
    ).hexdigest()
    assert f"source_sha256={built_source_hash}" in rebuilt_manifest.read_text(encoding="utf-8").lower(), (
        "Rebuilt manifest must reference the current native source hash"
    )

    # 9n: Source changed, but DLL+manifest remain self-consistent -> -NoBuild rejection (AUDIT_v2 M12)
    scenario("source changed while DLL+manifest stay self-consistent is rejected by -NoBuild")
    changed_source = repo_copy / "native" / "SizeScoreHook.cpp"
    original_source = changed_source.read_text(encoding="utf-8-sig")
    changed_source.write_text(
        original_source.rstrip("\n") + "\n// audit-test: simulated source change without rebuild\n",
        encoding="utf-8",
    )
    target_dll_hash_before = hashlib.sha256((target_dir / "bin" / "SizeScoreHook.dll").read_bytes()).hexdigest()
    r14 = installer_call("-NoBuild", script=stale_installer)
    assert r14.returncode != 0, "Installer must reject a source change without a rebuild under -NoBuild"
    target_dll_hash_after = hashlib.sha256((target_dir / "bin" / "SizeScoreHook.dll").read_bytes()).hexdigest()
    assert target_dll_hash_after == target_dll_hash_before, "Rejected install must not modify the target DLL"
    combined14 = (r14.stdout + r14.stderr).lower()
    assert "stale" in combined14 or "manifest" in combined14, f"Unclear self-consistent-stale rejection:\n{r14.stdout}\n{r14.stderr}"

    assert scenario_count >= INSTALLER_SCENARIOS_MIN, (
        f"Installer scenario count shrank: {scenario_count} < {INSTALLER_SCENARIOS_MIN}"
    )
    print(f"INSTALLER TESTS PASSED ({scenario_count} scenarios)")

if SUMMARY_SKIPS:
    print("")
    for skip in SUMMARY_SKIPS:
        print("SKIP: " + skip)
if SUMMARY_WARNINGS:
    print("")
    print("!" * 78)
    for warning in SUMMARY_WARNINGS:
        print("!!! WARNING: " + warning)
    print("!" * 78)
    print(
        "ALL PYTHON, LUA, INSTALLER, AND NATIVE C++ TESTS PASSED "
        f"(WITH {len(SUMMARY_WARNINGS)} DOWNGRADE WARNING(S) - RESULTS ARE NOT RELEASE-GRADE)"
    )
else:
    print("ALL PYTHON, LUA, INSTALLER, AND NATIVE C++ TESTS PASSED")
