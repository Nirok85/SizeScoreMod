import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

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

# 2. Validate config.lua defaults and removed decoy knob
cfg_path = str(MOD_ROOT / "Scripts" / "config.lua").replace("\\", "/")
cfg = lua.eval(f"dofile({cfg_path!r})")
assert cfg["enabled"] is True
assert cfg["rounding"] == "carry"
assert cfg["require_private_lobby"] is True
assert cfg["respect_no_mods_tag"] is True
assert cfg["allow_degraded_fallback"] is False
assert cfg["decoy_multiplier"] is None
print("CONFIG OK")

# 3. Run Lua unit tests (math, deterministic overrides, fail-closed policy)
test_path = str(ROOT / "tests" / "test_size_math.lua").replace("\\", "/")
lua.execute(f"dofile({test_path!r})")
print("LUA UNIT TESTS PASSED")

# 4. Native C++ DLL hook & FFrame / IPC serialization tests
dll_src = MOD_ROOT / "bin" / "SizeScoreHook.dll"
assert dll_src.is_file(), f"Missing built DLL at {dll_src}"


def find_vcvars64() -> Path | None:
    if shutil.which("cl.exe"):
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
        for ver in ("18", "2022", "2019"):
            for ed in ("Community", "Professional", "Enterprise", "BuildTools"):
                cand = Path(base) / "Microsoft Visual Studio" / ver / ed / "VC" / "Auxiliary" / "Build" / "vcvars64.bat"
                if cand.is_file():
                    return cand
    return None


with tempfile.TemporaryDirectory(prefix="sizescore_native_test_") as tmp:
    tmp_path = Path(tmp)
    (tmp_path / "bin").mkdir()
    (tmp_path / "runtime").mkdir()
    shutil.copy2(dll_src, tmp_path / "bin" / "SizeScoreHook.dll")

    exe_path = tmp_path / "test_native_hook.exe"
    cpp_path = ROOT / "tests" / "test_native_hook.cpp"

    vcvars = find_vcvars64()
    bat_path = tmp_path / "build_test.bat"
    if shutil.which("cl.exe"):
        bat_path.write_text(
            f'@echo off\ncl.exe /nologo /O2 /W4 /MD /EHsc "{cpp_path}" /Fe:"{exe_path}"\n',
            encoding="utf-8",
        )
    elif vcvars:
        bat_path.write_text(
            f'@echo off\ncall "{vcvars}" >nul\nif errorlevel 1 exit /b 1\ncl.exe /nologo /O2 /W4 /MD /EHsc "{cpp_path}" /Fe:"{exe_path}"\n',
            encoding="utf-8",
        )
    else:
        raise RuntimeError("No MSVC cl.exe / vcvars64.bat found to compile test_native_hook.cpp")

    comp = subprocess.run(["cmd", "/c", str(bat_path)], cwd=tmp_path, capture_output=True, text=True)
    if comp.returncode != 0:
        print(comp.stdout)
        print(comp.stderr, file=sys.stderr)
        raise RuntimeError(f"Failed compiling test_native_hook.cpp (exit {comp.returncode})")

    run = subprocess.run([str(exe_path), str(tmp_path)], capture_output=True, text=True)
    print(run.stdout.strip())
    if run.returncode != 0:
        print(run.stderr, file=sys.stderr)
        raise RuntimeError(f"test_native_hook.exe failed (exit {run.returncode})")

print("ALL PYTHON, LUA, AND NATIVE C++ TESTS PASSED")
