"""Build the 2423112 entry with LuaJIT 2.1 FR2 and the local Public Patcher Kit."""
import ctypes as C
import os
from pathlib import Path
import shutil
import sys

ROOT = Path(__file__).resolve().parents[1]
KIT = ROOT / "reference/cpdd-english/lani27-patcher-kit/Public-Patcher-Kit/source/tool/src"
sys.path.insert(0, str(KIT))
from c7_stringdb import decrypt_c7_luajit, encrypt_c7_luajit

SOURCE = ROOT / "patch_payload"
ENTRY = Path("Binaries/Win64/lua/Launch/Base/CPDDTranslation.lua")
MODS = SOURCE / "Saved/Mods"
DLL = os.getenv("ABSRU_LUA51", r"C:\Program Files\obs-studio\bin\64bit\lua51.dll")


def check(ok, what):
    if not ok:
        raise ValueError(what)


def run(script, source, name):
    """Use a fresh Lua state. Pass source/bytecode as a length-delimited argument."""
    lua = C.CDLL(DLL)
    lua.luaL_newstate.restype = C.c_void_p
    lua.lua_tolstring.restype = C.c_void_p
    state = C.c_void_p(lua.luaL_newstate())
    check(state.value, "luaL_newstate")
    try:
        lua.luaL_openlibs(state)
        code = script.encode()
        rc = lua.luaL_loadbuffer(state, code, len(code), b"@BuildNativeLoader")
        if not rc:
            lua.lua_pushlstring(state, source, len(source))
            lua.lua_pushstring(state, name.encode())
            rc = lua.lua_pcall(state, 2, 1, 0)
        size = C.c_size_t()
        ptr = lua.lua_tolstring(state, -1, C.byref(size))
        result = C.string_at(ptr, size.value) if ptr else b""
        check(not rc, result.decode(errors="replace") if rc else "")
        return result
    finally:
        lua.lua_close(state)


def build():
    files = [MODS / name for name in ("bootstrap.lua", "manifest.lua", "translation-overrides.lua")]
    # These literal tables are handled by Init.loadDataModule, even with no Lua parser.
    for path in sorted((MODS / "lua/mods").rglob("*.lua")):
        if not path.name.startswith(("RuntimeTextGemini_", "LanguageSourceIndex_", "StringDbPack", "WidgetNameIndex.")):
            files.append(path)
    modules = []
    for path in files:
        key = path.relative_to(MODS).as_posix()
        body = path.read_text(encoding="utf-8-sig")
        modules.append(f'    ["{key}"] = function(...)\n{body}\n    end,')
    template = Path(__file__).with_name("NativeEntry.lua").read_text(encoding="utf-8")
    check(template.count("-- @MODULES@") == 1, "entry template")
    src = template.replace("-- @MODULES@", "\n".join(modules)).encode()
    plain = run("local src,name=...; return string.dump(assert(loadstring(src,name)))",
                src, "@Launch/Base/CPDDTranslation.lua")
    check(plain.startswith(b"\x1bLJ\x02\x08"), "LuaJIT FR2 with debug info required")
    encoded = encrypt_c7_luajit(plain)
    check(encoded.startswith(b"\x1bLJ\x82\x08"), "not native C7")
    check(decrypt_c7_luajit(encoded) == (plain, True), "native round trip")
    # A companion returns (source, function), which is not the entry contract.
    old = (SOURCE / ENTRY.with_suffix(".lua.compat.luac")).read_bytes()
    decoded, native = decrypt_c7_luajit(old)
    check(native and encrypt_c7_luajit(decoded) == old, "reference codec round trip")
    check(run("local f=assert(loadstring(...)); local s,c=f(); assert(type(c)=='function'); return s",
              decoded, "@companion") == (SOURCE / ENTRY).read_bytes(), "reference companion")
    test = Path(__file__).with_name("TestNativeLoader.lua").read_text(encoding="utf-8")
    for mode in ("failure", "normal", "settings"):
        print(run(test, plain, mode).decode())
    print(f"C7 entry: {len(files)} modules, {len(encoded)} bytes")
    return encoded


if __name__ == "__main__":
    os.chdir(ROOT)
    data = build()
    if len(sys.argv) == 2:
        target = Path(sys.argv[1]).resolve()
        check(target.is_relative_to((ROOT / "temp").resolve()) and not target.exists(), "new staging directory required")
        shutil.copytree(SOURCE, target, ignore=shutil.ignore_patterns("*.compat.luac"))
        (target / ENTRY).write_bytes(data)
        check((target / ENTRY).read_bytes() == data, "staged entry mismatch")
