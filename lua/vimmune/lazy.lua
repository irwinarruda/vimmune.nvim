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
---@field held boolean vimmune.json blocks exactly this commit

---@class vimmune.Installed
---@field name string
---@field plugin LazyPlugin
---@field commit? string

M.updates = {} ---@type table<string, vimmune.Update>
M.installed = {} ---@type table<string, vimmune.Installed>
local fresh = false

-- Fetches (every plugin, or the ones given) with lazy's own check
---@param cb fun()
---@param plugins? LazyPlugin[]
function M.check(cb, plugins)
  require("lazy.manage").check({ show = false, plugins = plugins }):wait(function()
    vim.schedule(function()
      M.refresh()
      cb()
    end)
  end)
end

-- Reads what is installed and what lazy would update to, from what git already
-- fetched. Plugins you pinned yourself are left out of the updates; plugins
-- vimmune pinned stay in, marked as held while upstream has nothing newer.
function M.refresh()
  local Config = require("lazy.core.config")
  local Git = require("lazy.manage.git")
  local pinned = require("vimmune.store").read().pinned
  M.updates, M.installed, fresh = {}, {}, true
  for name, plugin in pairs(Config.plugins) do
    if plugin.url and plugin._.installed and not plugin._.is_local then
      local info = Git.info(plugin.dir)
      M.installed[name] = { name = name, plugin = plugin, commit = info and info.commit }
      local guarded = pinned[name]
      if info and (guarded or not plugin.pin) then
        local ok, target = pcall(Git.get_target, plugin)
        if ok and target and target.commit and info.commit ~= target.commit then
          M.updates[name] = {
            name = name,
            plugin = plugin,
            from = info.commit,
            to = target.commit,
            branch = target.branch,
            held = guarded ~= nil and guarded.blocked == target.commit,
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

-- The string your spec used for the plugin ("folke/trouble.nvim" or a url),
-- which vimmune.spec needs to write a fragment that merges into it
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
        local info = require("lazy.manage.git").info(p.dir)
        local at = info and info.commit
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
