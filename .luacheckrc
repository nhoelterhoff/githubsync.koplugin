-- Luacheck configuration tailored for KOReader / LuaJIT + Lua 5.4 tests.
std = "luajit"
max_line_length = 120
self = false
unused_args = true

files["tests/run.lua"] = {
    max_line_length = 160,
}
