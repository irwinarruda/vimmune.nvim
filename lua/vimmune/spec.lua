-- Imported by lazy.nvim on every spec load:
--   { "irwinarruda/vimmune.nvim", import = "vimmune.spec" }
--
-- It turns vimmune.json into spec fragments, so lazy itself enforces the
-- decisions: a pinned plugin gets `pin = true` (no update moves it) and a
-- quarantined one gets `enabled = false` (never installed or loaded again).
-- `optional` keeps a fragment from adding a plugin your config no longer has.
-- A fragment names the plugin and never its source: another url would make lazy
-- delete the plugin and clone it again.
--
-- Requiring a vimmune module here would make lazy load the plugin mid-parse,
-- so the store is loaded by path instead.
local dir = debug.getinfo(1, "S").source:sub(2):match("(.*[/\\])")
local data, err = dofile(dir .. "store.lua").read()
if err then
  vim.schedule(function()
    vim.notify("vimmune: " .. err, vim.log.levels.ERROR)
  end)
end

local specs = {}
for name in pairs(data.pinned) do
  -- the mark tells this pin from one of yours
  specs[#specs + 1] = { name, pin = true, optional = true, vimmune = true }
end
for name in pairs(data.quarantined) do
  specs[#specs + 1] = { name, enabled = false, optional = true }
end
return specs
