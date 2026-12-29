-- Everything vimmune needs from lazy.nvim's manager: fetching, listing pending
-- updates and installed plugins, updating to an exact commit, pinning and
-- uninstalling. What happens inside the :Lazy window is vimmune.guard's job.
local M = {}

---@class vimmune.Update
---@field name string
---@field plugin LazyPlugin
---@field from string installed commit
---@field to string commit lazy would check out
---@field branch? string

---@class vimmune.Installed
---@field name string
---@field plugin LazyPlugin
---@field commit? string

M.updates = {} ---@type table<string, vimmune.Update>
M.installed = {} ---@type table<string, vimmune.Installed>
M.moved = {} ---@type table<string, LazyPlugin> their spec has a new url, so lazy will clone them again
local fresh = false

-- Fetches (every plugin, or the ones given) with lazy's own check
---@param cb fun()
---@param plugins? LazyPlugin[]
function M.check(cb, plugins)
  M.refresh()
  if next(M.moved) then
    -- lazy can't fetch these before it has cloned them again
    plugins = vim.tbl_filter(function(plugin)
      return M.moved[plugin.name] == nil
    end, plugins or vim.tbl_map(function(i)
      return i.plugin
    end, vim.tbl_values(M.installed)))
  end
  require("lazy.manage").check({ show = false, plugins = plugins }):wait(function()
    vim.schedule(function()
      M.refresh()
      cb()
    end)
  end)
end

-- A pin of your own, under the one vimmune.spec may have added. lazy stacks the
-- specs of a plugin as metatables.
---@param plugin LazyPlugin
---@return boolean
function M.pinned_by_you(plugin)
  local mt = getmetatable(plugin)
  while mt and type(mt.__index) == "table" do
    local spec = mt.__index
    if rawget(spec, "pin") ~= nil and not rawget(spec, "vimmune") then
      return rawget(spec, "pin") == true -- the last one you wrote wins
    end
    mt = getmetatable(spec)
  end
  return false
end

-- Specs may give a commit in short; everything here compares whole ones
local function full_commit(dir, commit)
  if #commit >= 40 then
    return commit
  end
  local res = vim.system({ "git", "-C", dir, "rev-parse", "--verify", "--quiet", commit .. "^{commit}" }, {
    text = true,
    env = { GIT_DIR = dir .. "/.git", GIT_WORK_TREE = dir },
  }):wait()
  return res.code == 0 and vim.trim(res.stdout) or commit
end

-- The commit a plugin is at right now
---@param plugin LazyPlugin
---@return string?
function M.commit(plugin)
  local info = require("lazy.manage.git").info(plugin.dir)
  return info and info.commit
end

-- Reads what is installed and what lazy would update to, from what git already
-- fetched. Plugins you pinned yourself are left out of the updates; plugins
-- vimmune pinned stay in.
function M.refresh()
  local Config = require("lazy.core.config")
  local Git = require("lazy.manage.git")
  local pinned = require("vimmune.store").read().pinned
  M.updates, M.installed, M.moved, fresh = {}, {}, {}, true
  for name, plugin in pairs(Config.plugins) do
    if plugin.url and plugin._.installed and not plugin._.is_local then
      local info = Git.info(plugin.dir)
      M.installed[name] = { name = name, plugin = plugin, commit = info and info.commit }
      local guarded = pinned[name]
      if Git.get_origin(plugin.dir) ~= plugin.url then
        -- what the old repository offers says nothing about the new one
        M.moved[name] = plugin
      elseif info and not (guarded and M.pinned_by_you(plugin) or not guarded and plugin.pin) then
        local ok, target = pcall(Git.get_target, plugin)
        local to = ok and target and target.commit and full_commit(plugin.dir, target.commit)
        if to and to ~= info.commit then
          M.updates[name] = {
            name = name,
            plugin = plugin,
            from = info.commit,
            to = to,
            branch = target.branch,
          }
        end
      end
    end
  end
end

function M.ensure()
  if not fresh then
    M.refresh()
  end
end

-- The names of a table of updates or plugins, in lazy's order
---@return string[]
function M.names(map)
  local names = vim.tbl_keys(map)
  table.sort(names, function(a, b)
    return a:lower() < b:lower()
  end)
  return names
end

---@param name string
---@return LazyPlugin?
function M.get(name)
  return require("lazy.core.config").plugins[name]
end

-- Where the plugin comes from, as your spec says it ("folke/trouble.nvim" or a
-- url), for whoever reads vimmune.json
function M.source(plugin)
  return plugin[1] or plugin.url
end

-- Pins for the rest of this session; vimmune.spec pins it on the next start
function M.pin(plugin)
  plugin.pin = true
end

-- Updates the approved plugins to exactly the reviewed commits, even if
-- upstream moved again since the review. Lazy fetches once more during the
-- update, so `commit` is what keeps the install to what was audited.
---@param updates vimmune.Update[]
---@param cb fun(results: {name: string, ok: boolean, to?: string, error?: string}[])
function M.apply(updates, cb)
  local plugins, saved = {}, {}
  for _, u in ipairs(updates) do
    local p = u.plugin
    saved[p] = { commit = rawget(p, "commit"), pin = rawget(p, "pin") }
    -- plugin specs inherit through metatables, so a vimmune pin is overridden
    -- with false rather than cleared
    p.pin = false
    p.commit = u.to
    plugins[#plugins + 1] = p
  end
  require("lazy.manage").update({ plugins = plugins, show = false }):wait(function()
    vim.schedule(function()
      local Config = require("lazy.core.config")
      local results = {}
      for p, s in pairs(saved) do
        p.commit, p.pin = s.commit, s.pin
      end
      for _, u in ipairs(updates) do
        -- the update reloads specs, so read the fresh plugin object
        local p = Config.plugins[u.name] or u.plugin
        local errors = {}
        for _, task in ipairs(p._.tasks or {}) do
          if task:has_errors() then
            errors[#errors + 1] = task:output(vim.log.levels.ERROR)
          end
        end
        local at = M.commit(p)
        results[#results + 1] = {
          name = u.name,
          ok = #errors == 0 and at == u.to,
          to = at,
          error = #errors > 0 and table.concat(errors, "\n") or (at ~= u.to and "ended at " .. tostring(at)) or nil,
        }
      end
      cb(results)
    end)
  end)
end

-- Deletes the plugin from disk and reloads the specs, so the quarantine in
-- vimmune.json disables it for the rest of the session too
---@param plugin LazyPlugin
---@param cb fun(ok: boolean, err?: string)
function M.uninstall(plugin, cb)
  require("lazy.manage").clean({ plugins = { plugin }, show = false }):wait(function()
    vim.schedule(function()
      local gone = vim.uv.fs_stat(plugin.dir) == nil
      pcall(require("lazy.core.plugin").load)
      vim.api.nvim_exec_autocmds("User", { pattern = "LazyRender", modeline = false })
      cb(gone, not gone and ("could not delete " .. plugin.dir) or nil)
    end)
  end)
end

return M
