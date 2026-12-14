-- The two flows, audit and deep scan, and what happens with their verdicts.
--
-- Audit: fetch -> list pending updates -> build the workspace -> one AI turn
-- reviews every update -> approved ones are installed at the exact reviewed
-- commit, blocked ones are pinned in vimmune.json.
--
-- Deep scan: a blocked plugin's installed version is reviewed as a whole
-- package, as a follow-up turn in the same thread when there is one. If it
-- fails, the package is quarantined in vimmune.json and uninstalled.
local Thread = require("vimmune.thread")
local lazy = require("vimmune.lazy")
local prompt = require("vimmune.prompt")
local provider = require("vimmune.provider")
local store = require("vimmune.store")
local workspace = require("vimmune.workspace")

local M = {}

---@type vimmune.Thread?
M.thread = nil

local function cfg()
  return require("vimmune.config").options
end

local function ui()
  return require("vimmune.ui")
end

local function plural(n, word)
  return ("%d %s%s"):format(n, word, n == 1 and "" or "s")
end

-- Runs fn over list with at most `limit` in flight, then calls done
local function each(list, limit, fn, done)
  local next_i, running, finished = 0, 0, 0
  if #list == 0 then
    return done()
  end
  local function pump()
    while running < limit and next_i < #list do
      next_i = next_i + 1
      running = running + 1
      fn(list[next_i], function()
        running = running - 1
        finished = finished + 1
        if finished == #list then
          done()
        else
          pump()
        end
      end)
    end
  end
  pump()
end

local function compact_findings(findings)
  local ret = {}
  for i, f in ipairs(findings or {}) do
    if i > 10 then
      break
    end
    ret[#ret + 1] = {
      severity = f.severity,
      category = f.category,
      file = f.file,
      line = tonumber(f.line),
      detail = f.detail,
    }
  end
  return ret
end

local function record(thread, v, extra)
  return vim.tbl_extend("force", {
    risk = v.risk,
    summary = v.summary,
    findings = #v.findings > 0 and compact_findings(v.findings) or nil,
    provider = thread.provider,
    model = thread.model,
    date = os.date("%Y-%m-%d"),
  }, extra)
end

-- A review keeps the model and effort it started with, even if the picker
-- changes them while it runs
local function new_thread(kind, id)
  local thread = Thread.new(kind, id)
  thread.options = vim.deepcopy(provider.options(id))
  return thread
end

---@param thread vimmune.Thread
---@param read_dirs string[]
local function start_session(thread, read_dirs)
  local session, err = provider.start_session(thread.provider, {
    cwd = thread.ws,
    instructions = prompt.instructions,
    read_dirs = read_dirs,
    options = thread.options,
  }, function(ev)
    thread:apply(ev)
  end)
  if not session then
    thread:notice("Could not start " .. thread.provider .. ": " .. tostring(err), "error")
    thread:set_phase(nil, "failed")
    return false
  end
  thread.session = session
  thread.on_turn_completed = function(turn)
    M.on_turn(thread, turn)
  end
  return true
end

local function send(thread, purpose, title, text, extra)
  thread:request(purpose, title, text, extra)
  thread.session.send_turn(text)
end

function M.stop_session(thread)
  if thread and thread.session then
    thread.session.stop_session()
    thread.session = nil
  end
end

---@param opts? {provider?: string}
function M.audit(opts)
  opts = opts or {}
  local current = M.thread
  if current and current:active() and not opts.provider then
    return ui().open(current)
  end
  M.stop_session(current)

  local thread = new_thread("audit", opts.provider or cfg().provider)
  M.thread = thread
  ui().open(thread)
  thread:set_phase("Fetching updates")

  lazy.check(function()
    if thread.status == "stopped" then
      return
    end
    local pinned = store.read().pinned
    local updates = lazy.pending(pinned)
    thread.updates = updates
    if #updates == 0 then
      thread:notice("Every plugin is up to date. Nothing to audit.", "ok")
      return thread:set_phase(nil, "idle")
    end
    for _, u in ipairs(updates) do
      thread.state[u.name] = "preparing"
    end
    thread:set_phase("Preparing " .. plural(#updates, "update"))
    thread.ws = workspace.create("audit")
    each(updates, 4, function(u, done)
      workspace.prepare_update(thread.ws, u, function()
        thread.state[u.name] = "reviewing"
        thread:changed()
        done()
      end)
    end, function()
      if thread.status == "stopped" then
        return
      end
      local dirs = vim.tbl_map(function(u)
        return u.plugin.dir
      end, updates)
      if not start_session(thread, dirs) then
        return
      end
      thread:set_phase("Reviewing " .. plural(#updates, "update"))
      local text = prompt.audit(updates, pinned, cfg().inline_diff_kb * 1024)
      send(thread, "audit", ("Audit %s · %.1f KB"):format(plural(#updates, "update"), #text / 1024), text)
    end)
  end)
end

---@param thread vimmune.Thread
---@param turn vimmune.Turn
function M.on_turn(thread, turn)
  thread.phase = nil
  if turn.purpose == "audit" then
    M.on_audit(thread, turn)
  elseif turn.purpose == "scan" then
    M.on_scan(thread, turn)
  end
  thread:changed()
end

---@param thread vimmune.Thread
---@param turn vimmune.Turn
function M.on_audit(thread, turn)
  local names = vim.tbl_map(function(u)
    return u.name
  end, thread.updates)
  if turn.state ~= "completed" then
    for _, name in ipairs(names) do
      thread.state[name] = thread.verdicts[name] and thread.state[name] or "unreviewed"
    end
    return thread:notice("The audit did not finish, so nothing was installed or pinned.", "error")
  end
  local verdicts, err = prompt.parse(thread:turn_text(turn), names)
  if not verdicts then
    if not turn.retried then
      return send(
        thread,
        "audit",
        "Ask for the verdict block",
        ("Your reply has no valid vimmune verdict block (%s). Reply with only that block now, covering: %s."):format(
          err,
          table.concat(names, ", ")
        ),
        { retried = true }
      )
    end
    for _, name in ipairs(names) do
      thread.state[name] = "unreviewed"
    end
    return thread:notice("The reviewer gave no usable verdict, so nothing was installed or pinned.", "error")
  end

  local approved, blocked = {}, {}
  for _, u in ipairs(thread.updates) do
    local v = verdicts[u.name]
    thread.verdicts[u.name] = v
    if not v then
      thread.state[u.name] = "unreviewed"
    elseif v.verdict == "approve" then
      thread.state[u.name] = "approved"
      approved[#approved + 1] = u
    else
      thread.state[u.name] = "blocked"
      blocked[#blocked + 1] = u
    end
  end

  if #blocked > 0 then
    store.update(function(data)
      for _, u in ipairs(blocked) do
        data.pinned[u.name] = record(thread, verdicts[u.name], {
          source = lazy.source(u.plugin),
          commit = u.from,
          blocked = u.to,
        })
      end
    end)
    for _, u in ipairs(blocked) do
      lazy.pin(u.plugin)
    end
    thread:notice(
      ("%s pinned in %s. Press s on one to deep-scan the version you have installed."):format(
        plural(#blocked, "blocked update"),
        vim.fn.fnamemodify(store.path(), ":~")
      ),
      "warn"
    )
  end
  local missing = #thread.updates - #approved - #blocked
  if missing > 0 then
    thread:notice(plural(missing, "update") .. " got no verdict and stay as they are.", "warn")
  end
  if #approved == 0 then
    return
  end
  if cfg().auto_update then
    M.apply(thread)
  else
    thread:notice(("Press a to install %s."):format(plural(#approved, "approved update")), "info")
  end
end

-- Installs the approved updates at the commits that were reviewed
---@param thread? vimmune.Thread
function M.apply(thread)
  thread = thread or M.thread
  if not thread or thread:active() then
    return
  end
  local list = {}
  for _, u in ipairs(thread.updates) do
    if thread.state[u.name] == "approved" then
      list[#list + 1] = u
      thread.state[u.name] = "installing"
    end
  end
  if #list == 0 then
    return vim.notify("vimmune: no approved updates waiting", vim.log.levels.INFO)
  end
  -- an approval releases an earlier pin
  store.update(function(data)
    for _, u in ipairs(list) do
      data.pinned[u.name] = nil
    end
  end)
  thread:set_phase("Installing " .. plural(#list, "approved update"), "running")
  lazy.apply(list, function(results)
    local ok = 0
    for _, r in ipairs(results) do
      if r.ok then
        ok = ok + 1
        thread.state[r.name] = "installed"
      else
        thread.state[r.name] = "failed"
        thread:notice(r.name .. " did not update: " .. tostring(r.error), "error")
      end
    end
    thread:notice(("Installed %d of %s."):format(ok, plural(#list, "approved update")), ok == #list and "ok" or "warn")
    thread:set_phase(nil, "idle")
  end)
end

---@param name string
function M.scan(name)
  local plugin = lazy.get(name)
  if not plugin or not plugin._.installed or plugin._.is_local then
    return vim.notify("vimmune: " .. name .. " is not an installed git plugin", vim.log.levels.ERROR)
  end
  local thread = M.thread
  if thread and thread:active() then
    return vim.notify("vimmune: wait for the current review to finish (or stop it with <C-c>)", vim.log.levels.WARN)
  end
  -- continue in the audit's thread when this plugin was part of it: the
  -- reviewer keeps the context of why the update was blocked
  local reuse = thread and thread.session and thread.kind == "audit" and thread:update(name) ~= nil
  if not reuse then
    M.stop_session(thread)
    thread = new_thread("scan", cfg().provider)
    thread.ws = workspace.create("scan")
    M.thread = thread
    if not start_session(thread, { plugin.dir }) then
      return ui().open(thread)
    end
  end
  ui().open(thread)
  thread.state[name] = "scanning"
  thread:set_phase("Listing every file of " .. name, "preparing")
  workspace.prepare_scan(thread.ws, name, plugin.dir, function(inv)
    if thread.status == "stopped" then
      return
    end
    thread.inventory = thread.inventory or {}
    thread.inventory[name] = inv
    local pinned = store.read().pinned[name]
    local reason = pinned and pinned.summary or (thread.verdicts[name] and thread.verdicts[name].summary)
    thread:set_phase("Deep-scanning " .. name)
    send(thread, "scan", "Deep scan " .. name, prompt.scan(name, plugin, inv, reason), { target = name })
  end)
end

---@param thread vimmune.Thread
---@param turn vimmune.Turn
function M.on_scan(thread, turn)
  local name = turn.target
  if turn.state ~= "completed" then
    thread.state[name] = "unscanned"
    return thread:notice("The deep scan of " .. name .. " did not finish. Nothing was removed.", "error")
  end
  local verdicts, err = prompt.parse(thread:turn_text(turn), { name })
  local v = verdicts and verdicts[name]
  if not v then
    thread.state[name] = "unscanned"
    return thread:notice("The deep scan gave no usable verdict (" .. tostring(err or "missing entry") .. "). Nothing was removed.", "error")
  end
  thread.scans[name] = v
  if v.verdict == "approve" then
    thread.state[name] = thread.state[name] == "scanning" and "clean" or thread.state[name]
    local pinned = store.read().pinned[name]
    return thread:notice(
      "The installed version of " .. name .. " looks clean." .. (pinned and " Its update stays pinned." or ""),
      "ok"
    )
  end

  local plugin = lazy.get(name)
  if not plugin then
    return
  end
  local info = require("lazy.manage.git").info(plugin.dir)
  store.update(function(data)
    data.pinned[name] = nil
    data.quarantined[name] = record(thread, v, { source = lazy.source(plugin), commit = info and info.commit })
  end)
  thread.state[name] = "quarantined"
  if not cfg().auto_uninstall then
    return thread:notice(
      name .. " is quarantined: lazy disables it from the next start. Run :Lazy clean to delete it now.",
      "error"
    )
  end
  thread:set_phase("Uninstalling " .. name, "running")
  lazy.uninstall(plugin, function(ok, uerr)
    thread:set_phase(nil, "idle")
    if not ok then
      return thread:notice("Could not uninstall " .. name .. ": " .. tostring(uerr), "error")
    end
    thread.state[name] = "uninstalled"
    thread:notice(
      ("Uninstalled %s and quarantined it in vimmune.json, so lazy will not install it again. Remove it from your config, and restart Neovim: code it already loaded is still running."):format(
        name
      ),
      "error"
    )
  end)
end

-- A follow-up question in the current thread
function M.ask(text)
  local thread = M.thread
  if not thread or not thread.session then
    return vim.notify("vimmune: no live review thread to ask", vim.log.levels.WARN)
  end
  if thread:active() then
    return vim.notify("vimmune: wait for the reviewer to finish this turn", vim.log.levels.WARN)
  end
  send(thread, "chat", text, text)
end

function M.stop()
  local thread = M.thread
  if not thread then
    return
  end
  if thread.turn and thread.session then
    thread.session.interrupt_turn()
  elseif thread.status == "preparing" then
    thread:set_phase(nil, "stopped")
    thread:notice("Stopped.", "warn")
  end
end

-- Removes a plugin from vimmune.json, undoing a pin or a quarantine
function M.release(name)
  local found
  store.update(function(data)
    found = data.pinned[name] or data.quarantined[name]
    data.pinned[name] = nil
    data.quarantined[name] = nil
  end)
  if not found then
    return vim.notify("vimmune: " .. name .. " is not pinned or quarantined", vim.log.levels.WARN)
  end
  local plugin = lazy.get(name)
  if plugin then
    plugin.pin = false
  end
  pcall(require("lazy.core.plugin").load)
  vim.notify("vimmune: released " .. name .. ". Lazy can update or install it again.", vim.log.levels.INFO)
end

return M
