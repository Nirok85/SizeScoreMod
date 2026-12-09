from __future__ import annotations

import hashlib
import os
import shutil
import struct
import subprocess
import sys
import tempfile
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
    res_int = subprocess.run([sys.executable, "-c", child_code], capture_output=True, text=True)
    if res_int.stdout.strip():
        print(res_int.stdout.strip())
    if res_int.returncode != 0:
        print(res_int.stderr, file=sys.stderr)
        raise RuntimeError(f"test_main_integration.lua failed (exit {res_int.returncode})")
print("LUA INTEGRATION TESTS PASSED")


def find_vcvars64() -> Optional[Path]:
    if shutil.which("cl.exe") and shutil.which("rc.exe"):
        return None  # already in environment
    vswhere = Path(os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)")) / (
        r"Microsoft Visual Studio\Installer\vswhere.exe"
    )
    if vswhere.is_file():
        res = subprocess.run(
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
            capture_output=True,
            text=True,
            check=False,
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


def build_with_msvc(bat_lines: list[str], cwd: Path) -> None:
    vcvars = find_vcvars64()
    bat_path = cwd / "build_cmd.bat"
    prefix = ["@echo off"]
    if vcvars:
        prefix.append(f'call "{vcvars}" >nul')
        prefix.append("if errorlevel 1 exit /b 1")
    elif not (shutil.which("cl.exe") and shutil.which("rc.exe")):
        raise RuntimeError("No MSVC cl.exe / rc.exe / vcvars64.bat found")
    bat_path.write_text("\n".join(prefix + bat_lines) + "\n", encoding="utf-8")
    comp = subprocess.run(["cmd", "/c", str(bat_path)], cwd=cwd, capture_output=True, text=True)
    if comp.returncode != 0:
        print(comp.stdout)
        print(comp.stderr, file=sys.stderr)
        raise RuntimeError(f"MSVC build failed (exit {comp.returncode})")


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

    run = subprocess.run([str(exe_path), str(tmp_path)], capture_output=True, text=True)
    print(run.stdout.strip())
    if run.returncode != 0:
        print(run.stderr, file=sys.stderr)
        raise RuntimeError(f"test_native_hook.exe failed (exit {run.returncode})")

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
        res = subprocess.run([str(reg_exe), str(mode), str(ue4ss_dll), str(case_dir / "mod")], capture_output=True, text=True)
        if res.returncode != 0:
            print(res.stdout)
            print(res.stderr, file=sys.stderr)
            raise RuntimeError(f"test_ue4ss_registration mode {mode} failed (exit {res.returncode})")
    print("UE4SS registration C++ checks PASSED (4 modes)")

    # 7. Verify real UE4SS.dll PE exports & version if present on this machine
    real_ue4ss_candidates = [
        Path(os.environ["UE4SS_DLL_PATH"]) if os.environ.get("UE4SS_DLL_PATH") else None,
        Path(r"D:\SteamLibrary\steamapps\common\MECCHA CHAMELEON\Chameleon\Binaries\Win64\ue4ss\UE4SS.dll"),
    ]
    real_ue4ss = next((p for p in real_ue4ss_candidates if p and p.is_file()), None)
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
            print("WARNING: " + msg)
        else:
            raise RuntimeError(msg)

# 9. PowerShell installer syntax, install/upgrade, stale-DLL rejection, rollback, and uninstall tests
installer_path = ROOT / "Install-SizeScoreMod.ps1"
ps_check = subprocess.run(
    [
        "powershell.exe",
        "-NoProfile",
        "-Command",
        f"$e=$null; [System.Management.Automation.Language.Parser]::ParseFile('{installer_path}', [ref]$null, [ref]$e) | Out-Null; if ($e.Count -gt 0) {{ $e; exit 1 }}",
    ],
    capture_output=True,
    text=True,
)
assert ps_check.returncode == 0, f"PowerShell syntax check failed:\n{ps_check.stdout}\n{ps_check.stderr}"

with tempfile.TemporaryDirectory(prefix="sizescore_inst_test_") as tmp_inst:
    inst_root = Path(tmp_inst)
    game_dir = inst_root / "FakeGame"
    mods_dir = game_dir / "Chameleon" / "Binaries" / "Win64" / "ue4ss" / "Mods"
    mods_dir.mkdir(parents=True)
    sibling_mod = mods_dir / "SiblingMod"
    sibling_mod.mkdir()
    (sibling_mod / "keep.txt").write_text("keep", encoding="utf-8")

    def run_ps(cmd: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", cmd],
            capture_output=True,
            text=True,
        )

    # 9a: Fresh install
    r1 = run_ps(f'& "{installer_path}" -GameDir "{game_dir}" -NoBuild')
    assert r1.returncode == 0, f"Fresh install failed:\n{r1.stdout}\n{r1.stderr}"
    target_dir = mods_dir / "SizeScoreMod"
    assert (target_dir / "enabled.txt").is_file()
    assert (target_dir / "Scripts" / "main.lua").is_file()
    assert (target_dir / "bin" / "SizeScoreHook.dll").is_file()
    assert (target_dir / "bin" / "SizeScoreHook.sha256").is_file()
    assert (target_dir / "runtime").is_dir()

    # 9b: Upgrade preserves user config.lua and replaces shipped files
    user_cfg = "-- user custom\nreturn { max_multiplier = 4.2 }\n"
    (target_dir / "Scripts" / "config.lua").write_text(user_cfg, encoding="utf-8")
    (target_dir / "Scripts" / "config_defaults.lua").write_text("-- old overwritten", encoding="utf-8")
    r2 = run_ps(f'& "{installer_path}" -GameDir "{game_dir}" -NoBuild')
    assert r2.returncode == 0, f"Upgrade install failed:\n{r2.stdout}\n{r2.stderr}"
    assert (target_dir / "Scripts" / "config.lua").read_text(encoding="utf-8") == user_cfg
    assert (target_dir / "Scripts" / "config_defaults.lua").read_text(encoding="utf-8") != "-- old overwritten"

    # 9c: Stale DLL rejected under -NoBuild without modifying existing installation
    repo_copy = inst_root / "RepoCopy"
    shutil.copytree(ROOT, repo_copy, ignore=shutil.ignore_patterns(".git", "graphify-out", "runtime"))
    stale_installer = repo_copy / "Install-SizeScoreMod.ps1"
    (repo_copy / "Mod" / "SizeScoreMod" / "bin" / "SizeScoreHook.dll").write_bytes(b"FAKE_STALE_DLL")
    r3 = run_ps(f'& "{stale_installer}" -GameDir "{game_dir}" -NoBuild')
    assert r3.returncode != 0, "Expected -NoBuild with stale DLL to fail"
    assert (target_dir / "bin" / "SizeScoreHook.dll").read_bytes() == dll_src.read_bytes(), "Old DLL must remain intact on stale rejection"
    assert (target_dir / "Scripts" / "config.lua").read_text(encoding="utf-8") == user_cfg

    # 9d: Mid-swap failure rollback restores complete old installation (DLL, scripts, enabled.txt, config.lua)
    (target_dir / "Scripts" / "sentinel_old.txt").write_text("old_tree_marker", encoding="utf-8")
    rollback_cmd = f"""
    $script:moveCount = 0
    function Move-Item {{
        [CmdletBinding()]
        param([string]$Path, [string]$Destination, [switch]$Force, [string]$ErrorAction)
        $script:moveCount++
        if ($script:moveCount -eq 2) {{
            throw "Simulated mid-swap failure"
        }}
        Microsoft.PowerShell.Management\\Move-Item -Path $Path -Destination $Destination -Force:$Force -ErrorAction SilentlyContinue
    }}
    & "{installer_path}" -GameDir "{game_dir}" -NoBuild
    """
    r4 = run_ps(rollback_cmd)
    assert r4.returncode != 0, "Expected simulated mid-swap failure to throw"
    assert (target_dir / "Scripts" / "sentinel_old.txt").read_text(encoding="utf-8") == "old_tree_marker", "Full old tree must be restored on rollback"
    assert (target_dir / "Scripts" / "config.lua").read_text(encoding="utf-8") == user_cfg
    assert (target_dir / "bin" / "SizeScoreHook.dll").read_bytes() == dll_src.read_bytes()
    assert not any(p.name.startswith(".SizeScoreMod.") for p in mods_dir.iterdir()), "Staging/backup leftovers must be cleaned up"

    # 9e: Uninstall removes SizeScoreMod without touching sibling mods
    r5 = run_ps(f'& "{installer_path}" -GameDir "{game_dir}" -Uninstall')
    assert r5.returncode == 0, f"Uninstall failed:\n{r5.stdout}\n{r5.stderr}"
    assert not target_dir.exists(), "SizeScoreMod directory should be removed"
    assert (sibling_mod / "keep.txt").is_file(), "Sibling mod must remain untouched"

print("INSTALLER TESTS PASSED (5 scenarios)")
print("ALL PYTHON, LUA, INSTALLER, AND NATIVE C++ TESTS PASSED")
