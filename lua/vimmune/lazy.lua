-- Everything vimmune needs from lazy.nvim: the Audit button in the :Lazy view,
-- fetching, listing pending updates, updating to an exact commit, pinning and
-- uninstalling.
local M = {}

---@class vimmune.Update
---@field name string
---@field plugin LazyPlugin
---@field from string installed commit
---@field to string commit lazy would check out
---@field branch? string
---@field pinned boolean pinned by an earlier failed audit

-- Adds "Audit (<key>)" next to Update in the :Lazy header, binds the key in
-- that view, and makes `:Lazy audit` work. The view binds keys when it opens,
-- so this has to run before :Lazy is first shown.
function M.inject(key)
  local ok, ViewConfig = pcall(require, "lazy.view.config")
  if not ok or not key then
    return
  end
  ViewConfig.commands.audit = {
    id = 3.5, -- the header sorts by id: right after Update (3)
    button = true,
    key = key,
    desc = "Audit pending updates with vimmune, then install the approved ones",
  }
  require("lazy.view.commands").commands.audit = function()
    require("vimmune").audit()
  end
end

-- Runs lazy's own check (git fetch for every plugin) and calls back when done
function M.check(cb)
  require("lazy.manage").check({ show = false }):wait(function()
    vim.schedule(cb)
  end)
end

-- Plugins whose installed commit differs from the commit lazy would update to.
-- Plugins you pinned yourself are skipped. Plugins vimmune pinned are included
-- once upstream moves past the commit that was blocked.
---@param pinned table<string, table> vimmune.json pinned entries
---@return vimmune.Update[]
function M.pending(pinned)
  local Config = require("lazy.core.config")
  local Git = require("lazy.manage.git")
  local ret = {}
  for name, plugin in pairs(Config.plugins) do
    local guarded = pinned[name]
    if plugin.url and plugin._.installed and not plugin._.is_local and (guarded or not plugin.pin) then
      local info = Git.info(plugin.dir)
      local ok, target = pcall(Git.get_target, plugin)
      if info and ok and target and target.commit and info.commit ~= target.commit then
        if not (guarded and guarded.blocked == target.commit) then
          ret[#ret + 1] = {
            name = name,
            plugin = plugin,
            from = info.commit,
            to = target.commit,
            branch = target.branch,
            pinned = guarded ~= nil,
          }
        end
      end
    end
  end
  table.sort(ret, function(a, b)
    return a.name:lower() < b.name:lower()
  end)
  return ret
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
