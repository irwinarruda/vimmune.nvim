-- vimmune inside :Lazy. Three things, all through seams lazy offers:
--   * `:Lazy update`, `sync` and `install` (U, u, S, I and i in the window, and
--     `require("lazy").update()`) go through lazy's command table, so that is
--     where updates wait for their audit
--   * opening the window starts the audits of what it shows as pending
--   * the shields are extmarks in vimmune's own namespace, put back every time
--     lazy redraws its buffer
local lazy = require("vimmune.lazy")
local review = require("vimmune.review")
local status = require("vimmune.status")
local store = require("vimmune.store")

local M = {}

local api = vim.api
local plural = require("vimmune.ui.draw").plural
local ns = api.nvim_create_namespace("vimmune_lazy")
local original = {} ---@type table<string, fun(opts?: table)>
local waiting ---@type {sync: boolean?, [integer]: string}? updates to install once their audits end
local tried = {} ---@type table<string, boolean> updates audited on their own once
local fetching ---@type {all: boolean, [integer]: fun()}? who waits for the running check
local looked = false -- upstream was checked because :Lazy opened

local function cfg()
  return require("vimmune.config").options
end

---@return LazyView?
local function view()
  local View = package.loaded["lazy.view"]
  return View and View.visible() and View.view or nil
end

---@class vimmune.Split
---@field go string[] may be installed now
---@field busy string[] audit on its way
---@field todo string[] nobody looked at them
---@field held string[] blocked
---@field moving string[] being installed right now
---@field total integer all but the moving ones

-- The pending updates by where they stand
---@param names? string[] only these plugins
---@return vimmune.Split
function M.split(names)
  lazy.ensure()
  local data = store.read()
  local ret = { go = {}, busy = {}, todo = {}, held = {}, moving = {}, total = 0 }
  for _, name in ipairs(names or lazy.names(lazy.updates)) do
    local u = lazy.updates[name]
    if u then
      local s = status.update(u, data)
      if s.state == "updating" then
        ret.moving[#ret.moving + 1] = name
      else
        local list = s.go and ret.go or s.busy and ret.busy or s.state == "blocked" and ret.held or ret.todo
        list[#list + 1] = name
        ret.total = ret.total + 1
      end
    end
  end
  return ret
end

-- Why no audit can run on this machine, if that is so
---@return string?
local function no_reviewer()
  local provider = require("vimmune.provider")
  local id = cfg().provider
  if not provider.installed(id) then
    return ("no reviewer: `%s` is not installed"):format(provider.options(id).cmd or id)
  end
end

-- Starts the audits nobody asked for yet, once per update and session: one
-- that failed waits for you instead of failing again on every :Lazy
local function audit_pending()
  if not cfg().auto_audit or no_reviewer() then
    return
  end
  local todo = {}
  for _, name in ipairs(M.split().todo) do
    local key = name .. lazy.updates[name].to
    if not tried[key] then
      tried[key] = true
      todo[#todo + 1] = name
    end
  end
  if #todo > 0 then
    review.start(todo, "update")
  end
end

-- Shields -------------------------------------------------------------------

local frame = 1

-- Anything on its way: a check, an audit of any kind, an install
local function working()
  return fetching ~= nil or review.counts().running > 0 or next(status.updating) ~= nil
end

-- What the "Total: 52 plugins" line says about the updates
---@return string text, string hl
local function headline(split)
  if fetching then
    return "checking for updates", "VimmuneInfo"
  elseif #split.moving > 0 then
    return "updating " .. plural(#split.moving, "plugin"), "VimmuneInfo"
  elseif split.total == 0 then
    return "no updates to audit", "VimmuneDim"
  end
  local why = #split.busy == 0 and #split.todo > 0 and no_reviewer()
  if why then
    return why, "VimmuneWarn"
  end
  local parts, hl = {}, "VimmuneOk"
  local done = #split.go + #split.held
  if #split.busy > 0 or done > 0 then
    parts[1] = ("%d/%d updates audited"):format(done, split.total)
    hl = #split.busy > 0 and "VimmuneInfo" or #split.todo > 0 and "VimmuneWarn" or hl
  else
    parts[1], hl = plural(split.total, "update") .. " not audited", "VimmuneWarn"
  end
  if #split.held > 0 then
    parts[#parts + 1] = #split.held .. " blocked"
    hl = #split.busy == 0 and "VimmuneError" or hl
  end
  if waiting then
    parts[#parts + 1] = "updating when done"
  elseif #split.busy == 0 and #split.todo + #split.held > 0 and cfg().lazy_key then
    parts[#parts + 1] = cfg().lazy_key .. " for details"
  end
  return table.concat(parts, " · "), hl
end

local function draw()
  local v = view()
  if not v or not api.nvim_buf_is_valid(v.buf) then
    return
  end
  api.nvim_buf_clear_namespace(v.buf, ns, 0, -1)
  local spin = require("vimmune.ui.draw").spinner(frame)
  local data = store.read()
  for _, loc in ipairs(v.render.locations or {}) do
    if loc.kind ~= "clean" then
      local s = status.of(loc.name, data)
      local line = api.nvim_buf_get_lines(v.buf, loc.from - 1, loc.from, false)[1]
      local _, col = (line or ""):find(loc.name, 1, true)
      if col and s.state ~= "none" then
        -- the shield goes by the name; the words share the right side with
        -- lazy's own "updates available", which a narrow window can cut
        api.nvim_buf_set_extmark(v.buf, ns, loc.from - 1, col, {
          virt_text = { { " " .. (s.icon == "spin" and spin or s.icon), s.hl } },
          virt_text_pos = "inline",
        })
        if s.state ~= "audited" then
          api.nvim_buf_set_extmark(v.buf, ns, loc.from - 1, 0, {
            virt_text = { { " " .. s.label, s.hl } },
            virt_text_pos = "eol",
            priority = 1, -- before lazy's
          })
        end
      end
    end
  end

  local split = M.split()
  local locked = #split.busy + #split.todo > 0
  local text, hl = headline(split)
  -- one light for all of it, on our tab and on the line below: the spinner
  -- while something runs, else the shield in the color of the outcome
  local light = { working() and spin or cfg().ui.icons.shield, hl == "VimmuneDim" and "VimmuneBrand" or hl }
  for i, line in ipairs(api.nvim_buf_get_lines(v.buf, 0, 12, false)) do
    for _, button in ipairs(locked and { " Update (U) ", " Sync (S) " } or {}) do
      local from, to = line:find(button, 1, true)
      if from then
        api.nvim_buf_set_extmark(v.buf, ns, i - 1, from - 1, { end_col = to, hl_group = "VimmuneLocked", priority = 5000 })
      end
    end
    local tab = line:find(" Vimmune (", 1, true)
    if tab then
      -- lazy wraps its tabs without knowing about the icon: with no room for
      -- two more cells, it takes the gap before the tab
      local room = api.nvim_strwidth(line) + 2 < api.nvim_win_get_width(v.win)
      api.nvim_buf_set_extmark(v.buf, ns, i - 1, room and tab or tab - 2, {
        virt_text = { room and { light[1] .. " ", { "LazyButton", light[2] } } or light },
        virt_text_pos = room and "inline" or "overlay",
      })
    end
    if line:find("^%s*Total: ") or line:find("^%s*Tasks: ") then
      api.nvim_buf_set_extmark(v.buf, ns, i - 1, #line, {
        virt_text = { { "  " .. light[1] .. " ", light[2] }, { text, hl } },
        virt_text_pos = "inline",
      })
      break
    end
  end
end

local timer
-- Keeps the spinners turning, only while the window is open and something runs
local function animate()
  local busy = view() and working()
  if busy and not timer then
    timer = vim.uv.new_timer()
    timer:start(
      100,
      100,
      vim.schedule_wrap(function()
        frame = frame + 1
        draw()
        animate()
      end)
    )
  elseif not busy and timer then
    timer:stop()
    timer:close()
    timer = nil
  end
end

local function redraw()
  draw()
  animate()
end

-- Looks upstream for these plugins, or for all. One check at a time, since two
-- trip over git's locks: whoever asks meanwhile waits for the running one, and
-- looks again after it unless that one was for every plugin.
---@param names? string[]
---@param cb fun()
function M.fetch(names, cb)
  if fetching then
    fetching[#fetching + 1] = fetching.all and cb or function()
      M.fetch(names, cb)
    end
    return
  end
  fetching = { cb, all = not names }
  status.changed()
  lazy.check(function()
    local done = fetching
    fetching = nil
    for _, fn in ipairs(done) do
      fn()
    end
    status.changed()
  end, names and vim.tbl_map(lazy.get, names))
end

---@return boolean
function M.checking()
  return fetching ~= nil
end

-- Without lazy's own checker nobody has looked upstream yet, and there would be
-- nothing to audit: look once per session, when the plugin list opens
local function look()
  local v = view()
  if
    looked
    or fetching
    or not cfg().auto_audit
    or require("lazy.core.config").options.checker.enabled
    or not v
    or v.state.mode ~= "home"
  then
    return
  end
  looked = true
  M.fetch(nil, audit_pending)
end

-- lazy rewrites its whole buffer on every update, which drops our marks. The
-- on_lines callback runs inside that rewrite, so there is no frame without them.
local function attach()
  local v = view()
  if not v or vim.b[v.buf].vimmune then
    return
  end
  vim.b[v.buf].vimmune = true
  api.nvim_buf_attach(v.buf, false, {
    on_lines = function()
      draw()
    end,
  })
  lazy.refresh()
  look()
  if not fetching then -- else once it knows what is really new
    audit_pending()
  end
  redraw()
end

-- Guard ---------------------------------------------------------------------

---@param event "LazySyncPre"|"LazySync"
local function announce(event)
  api.nvim_exec_autocmds("User", { pattern = event, modeline = false })
end

-- Forgets the updates that wait for their audits
local function drop()
  if waiting and waiting.sync then
    announce("LazySync") -- it already cleaned and installed
  end
  waiting = nil
end

-- lazy's install checks out the newest commit of whatever it is given, also of
-- a plugin that is already there and only misses its build. That would be an
-- update, so those are pinned meanwhile: lazy builds them where they are.
---@param names? string[] everything that misses something, when left out
---@param opts table
---@param cb fun(updates: string[]) the ones that have an update to ask about
local function install(names, opts, cb)
  lazy.refresh()
  local plugins, updates, pins = {}, {}, {}
  for name, plugin in pairs(require("lazy.core.config").plugins) do
    if not names or vim.tbl_contains(names, name) then
      local pending = lazy.updates[name] or lazy.moved[name]
      if pending then
        updates[#updates + 1] = name
      end
      if not plugin._.installed or plugin._.build or names and not pending then
        plugins[#plugins + 1] = plugin
        if pending then
          pins[#pins + 1] = { plugin = plugin, was = rawget(plugin, "pin") }
          plugin.pin = true
        end
      end
    end
  end
  if names and #plugins == 0 then
    return cb(updates)
  end
  require("lazy.manage").install(vim.tbl_extend("force", opts, { plugins = plugins })):wait(vim.schedule_wrap(function()
    for _, pin in ipairs(pins) do
      pin.plugin.pin = pin.was
    end
    lazy.refresh()
    cb(updates)
    status.changed()
  end))
end

-- What an update also does besides updating: a plugin with a new url is a first
-- install, so lazy clones it again without an audit. Sync cleans and installs too.
---@param kind "update"|"sync"
---@param names? string[]
---@param fn fun()
local function before(kind, names, fn)
  local Manage = require("lazy.manage")
  local function rest()
    if kind ~= "sync" then
      return fn()
    end
    Manage.clean({ show = false }):wait(vim.schedule_wrap(function()
      install(nil, { show = false }, fn)
    end))
  end
  if kind == "sync" then
    announce("LazySyncPre") -- as lazy's own sync does
  end
  local moved = vim.tbl_filter(function(plugin)
    return not names or vim.tbl_contains(names, plugin.name)
  end, vim.tbl_values(lazy.moved))
  if #moved == 0 then
    return rest()
  end
  Manage.update({ plugins = moved, show = false }):wait(vim.schedule_wrap(function()
    lazy.refresh()
    local there, gone = {}, {}
    for _, plugin in ipairs(moved) do
      table.insert(lazy.installed[plugin.name] and there or gone, plugin.name)
    end
    if #there > 0 then
      vim.notify(
        ("vimmune: installed %s from a new url, not audited. Press s on it in vimmune to audit it."):format(table.concat(there, ", ")),
        vim.log.levels.WARN
      )
    end
    if #gone > 0 then
      vim.notify(
        ("vimmune: could not clone %s from its new url, and lazy already deleted the old copy."):format(table.concat(gone, ", ")),
        vim.log.levels.ERROR
      )
    end
    rest()
  end))
end

-- Installs what is safe as soon as the audits it waits for are over
local function settle()
  if not waiting then
    return
  end
  local split = M.split(waiting)
  if #split.busy > 0 then
    return
  end
  local sync = waiting.sync
  waiting = nil
  local note = {}
  if #split.held > 0 then
    note[1] = #split.held .. " blocked"
  end
  if #split.todo > 0 then
    note[#note + 1] = #split.todo .. " without a verdict"
  end
  local where = cfg().lazy_key and ": press " .. cfg().lazy_key .. " in :Lazy for details." or "."
  review.install(split.go, #note > 0 and table.concat(note, ", ") .. where or nil, function()
    if sync then
      announce("LazySync")
    end
  end)
end

-- Installs what passes once every pending audit is over
---@param names? string[]
---@param sync? boolean this ends a sync
function M.install_when_done(names, sync)
  local split = M.split(names)
  -- on top of what an earlier request still waits for
  waiting = waiting or {}
  waiting.sync = waiting.sync or sync
  for _, name in ipairs(vim.list_extend(vim.list_extend(split.busy, split.todo), split.go)) do
    if not vim.tbl_contains(waiting, name) then
      waiting[#waiting + 1] = name
    end
  end
  settle()
end

-- An update was asked for, from :Lazy or from vimmune. Goes ahead when every
-- update has its verdict; asks first when some don't.
---@param kind "update"|"sync"
---@param names? string[] only these plugins
---@param opts? table lazy's own options
---@param fetched? boolean
function M.request(kind, names, opts, fetched)
  lazy.refresh() -- your specs, or another Neovim, may have moved things
  local split = M.split(names)
  if split.total == #split.held and #split.moving > 0 then
    return vim.notify("vimmune: that update is already running")
  end
  if split.total == #split.held and not fetched then
    -- nothing known to install: look upstream first, like lazy's update does
    return M.fetch(names, function()
      M.request(kind, names, opts, true)
    end)
  end

  local function go(list)
    before(kind, names, function()
      review.install(list, nil, function()
        if kind == "sync" then
          announce("LazySync")
        end
      end)
    end)
  end
  if #split.busy + #split.todo == 0 then
    if #split.go == 0 then
      local failed = 0
      for name in pairs(lazy.installed) do
        local plugin = lazy.get(name)
        failed = failed + (plugin and require("lazy.core.plugin").has_errors(plugin) and 1 or 0)
      end
      vim.notify(
        failed > 0 and ("vimmune: could not check %s for updates"):format(plural(failed, "plugin"))
          or #split.held > 0 and ("vimmune: nothing to update, %s blocked"):format(plural(#split.held, "update"))
          or "vimmune: everything is up to date",
        failed > 0 and vim.log.levels.WARN or vim.log.levels.INFO
      )
    end
    return go(split.go)
  end

  -- the first answer decides what is asked about; verdicts that land while the
  -- question is open change what it says and offers
  local asked = vim.list_extend(vim.list_slice(split.todo), split.busy)
  require("vimmune.ui.confirm").open(function()
    split = M.split(names)
    local missing = #split.todo + #split.busy
    local lines = {}
    for i, name in ipairs(asked) do
      if i > 6 then
        lines[i] = { { ("  … %d more"):format(#asked - 6), "VimmuneDim" } }
        break
      end
      local s = status.of(name)
      lines[i] = { { "  " .. name }, { "  " .. s.label, s.hl } }
    end
    local before_it = vim.tbl_filter(function(name)
      return not vim.tbl_contains(asked, name)
    end, split.held)
    if #before_it > 0 then
      local who = #before_it == 1 and before_it[1] .. " stays" or #before_it .. " more stay"
      lines[#lines + 1] = { { "  " .. who .. " blocked, whatever you pick", "VimmuneDim" } }
    end
    local why = #split.todo > 0 and no_reviewer()
    if why then
      lines[#lines + 1] = { { "  " .. why, "VimmuneWarn" } }
    end

    local choices = {}
    if why then
      choices[1] = {
        key = "m",
        label = "Pick another reviewer",
        run = function()
          require("vimmune.ui.picker").open()
        end,
      }
    elseif missing > 0 then
      choices[1] = {
        key = "a",
        label = #split.todo > 0 and "Audit, then update what passes" or "Update what passes when the audits end",
        run = function()
          before(kind, names, function()
            review.start(M.split(names).todo, "update")
            M.install_when_done(names, kind == "sync")
            redraw()
          end)
        end,
      }
    end
    if #split.go > 0 then
      choices[#choices + 1] = {
        key = "s",
        label = missing > 0 and ("Update the %d that passed now"):format(#split.go) or ("Update the %d that passed"):format(#split.go),
        run = function()
          go(split.go)
        end,
      }
    end
    if waiting then
      choices[#choices + 1] = {
        key = "c",
        label = "Do not update when the audits end",
        run = function()
          drop()
          redraw()
        end,
      }
    end
    return {
      title = missing > 0 and ("%d of %s not audited yet"):format(missing, plural(split.total, "update"))
        or ("%s audited"):format(plural(split.total, "update")),
      lines = lines,
      choices = choices,
      -- skips the whole point of vimmune, so it is never next to the default
      apart = missing > 0 and {
        key = "!",
        label = ("Update %d now, %d not audited"):format(#split.go + missing, missing),
        hl = "VimmuneWarn",
        run = function()
          drop()
          -- lazy opens its window for this, under ours
          require("vimmune.ui").close()
          before(kind, names, function()
            -- what is blocked is never handed to lazy: a pin can be gone from
            -- vimmune.json, or sit on a plugin object that lazy has replaced
            lazy.refresh()
            split = M.split(names)
            local list = vim.list_extend(vim.list_extend(split.go, split.todo), split.busy)
            require("lazy.manage")
              .update({ plugins = vim.tbl_map(lazy.get, list), show = opts and opts.show })
              :wait(vim.schedule_wrap(function()
                if kind == "sync" then
                  announce("LazySync")
                end
              end))
          end)
        end,
      } or nil,
    }
  end)
end

---@param plugins? (string|LazyPlugin)[]
---@return string[]?
local function names_of(plugins)
  return plugins and vim.tbl_map(function(p)
    return type(p) == "string" and p or p.name
  end, vim.tbl_values(plugins)) or nil
end

-- Setup ---------------------------------------------------------------------

-- Adds "Vimmune (<key>)" next to Update in :Lazy, and `:Lazy vimmune`. The
-- window binds its keys when it opens, so this has to run before that.
local function add_button(key)
  require("lazy.view.config").commands.vimmune = {
    id = 3.5, -- the header sorts by id: right after Update (3)
    button = true,
    plugins = true,
    key = key,
    desc = "Open vimmune: what the audits found, and every plugin you can audit",
  }
  require("lazy.view.commands").commands.vimmune = function(opts)
    if opts and opts.plugins then
      return require("vimmune").audit(names_of(opts.plugins))
    end
    local v = view()
    local plugin = v and v.render:get_plugin()
    require("vimmune.ui").hub({ tab = "plugins", focus = plugin and plugin.name })
  end
end

function M.setup()
  if not pcall(require, "lazy.view.config") then
    return
  end
  if cfg().lazy_key then
    add_button(cfg().lazy_key)
  end
  local commands = require("lazy.view.commands").commands
  for _, kind in ipairs({ "update", "sync", "install", "check" }) do
    original[kind] = original[kind] or commands[kind]
  end
  local group = api.nvim_create_augroup("vimmune_guard", { clear = true })
  api.nvim_create_autocmd("User", {
    group = group,
    pattern = "VimmuneStatus",
    callback = vim.schedule_wrap(function()
      settle()
      redraw()
    end),
  })
  -- without the guard, :Lazy stays as it is; the hub still updates through here
  if not cfg().guard then
    return
  end
  -- scripts can't answer a question, so they get lazy's own command; pins still
  -- hold there through vimmune.spec. Another setup() can turn the guard off.
  local function wrap(kind, fn)
    if commands[kind] == original[kind] then
      commands[kind] = function(opts)
        if not cfg().guard or #api.nvim_list_uis() == 0 then
          return original[kind](opts)
        end
        fn(opts or {}, names_of(opts and opts.plugins))
      end
    end
  end
  for _, kind in ipairs({ "update", "sync" }) do
    wrap(kind, function(opts, names)
      if opts.show ~= false then
        require("lazy.view").show("update")
      end
      M.request(kind, names, opts)
    end)
  end
  wrap("install", function(opts, names)
    install(names, opts, function(updates)
      if names and #updates > 0 then
        if opts.show ~= false then
          require("lazy.view").show("update")
        end
        M.request("update", updates, opts)
      end
    end)
  end)
  -- two checks at once trip over git's locks
  wrap("check", function(opts)
    if not fetching then
      return original.check(opts)
    end
    fetching[#fetching + 1] = function()
      original.check(opts)
    end
  end)

  api.nvim_create_autocmd("FileType", {
    group = group,
    pattern = "lazy",
    callback = vim.schedule_wrap(attach),
  })
  api.nvim_create_autocmd("User", {
    group = group,
    pattern = { "LazyCheck", "LazyUpdate", "LazySync", "LazyInstall", "LazyClean", "LazyRestore", "LazyLog", "LazyReload" },
    callback = vim.schedule_wrap(function()
      lazy.refresh()
      if view() then
        audit_pending()
      end
      status.changed()
    end),
  })
  attach() -- :Lazy may be open already
end

return M
