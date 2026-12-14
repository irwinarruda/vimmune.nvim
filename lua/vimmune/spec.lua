-- Imported by lazy.nvim on every spec load:
--   { "irwinarruda/vimmune.nvim", import = "vimmune.spec" }
--
-- It turns vimmune.json into spec fragments, so lazy itself enforces the
-- decisions: a pinned plugin gets `pin = true` (no update moves it) and a
-- quarantined one gets `enabled = false` (never installed or loaded again).
-- `optional` keeps a fragment from adding a plugin your config no longer has.
--
-- Requiring a vimmune module here would make lazy load the plugin mid-parse,
-- so the store is loaded by path instead.
local dir = debug.getinfo(1, "S").source:sub(2):match("(.*[/\\])")
local data = dofile(dir .. "store.lua").read()

local specs = {}
for name, entry in pairs(data.pinned) do
  if entry.source then
    specs[#specs + 1] = { entry.source, name = name, pin = true, optional = true }
  end
end
for name, entry in pairs(data.quarantined) do
  if entry.source then
    specs[#specs + 1] = { entry.source, name = name, enabled = false, optional = true }
  end
end
return specs
