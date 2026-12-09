from pathlib import Path
from lupa import LuaRuntime

ROOT = Path(__file__).resolve().parent.parent
MOD_ROOT = ROOT / "Mod" / "SizeScoreMod"

lua = LuaRuntime()

# 1. Syntax check all Lua files shipped in Mod/SizeScoreMod/Scripts
for lua_file in sorted((MOD_ROOT / "Scripts").glob("*.lua")):
    path_str = str(lua_file).replace("\\", "/")
    lua.execute(f"assert(loadfile({path_str!r}))")
    print(f"SYNTAX OK: {lua_file.name}")

# 2. Validate config.lua returns expected table shape
cfg_path = str(MOD_ROOT / "Scripts" / "config.lua").replace("\\", "/")
cfg = lua.eval(f"dofile({cfg_path!r})")
assert cfg["enabled"] is True
assert cfg["rounding"] == "carry"
assert cfg["require_private_lobby"] is True
assert cfg["respect_no_mods_tag"] is True
print("CONFIG OK")

# 3. Run Lua unit tests
test_path = str(ROOT / "tests" / "test_size_math.lua").replace("\\", "/")
lua.execute(f"dofile({test_path!r})")
print("ALL LUA UNIT TESTS PASSED")
