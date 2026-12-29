-- Audits: one plugin, one reviewer, one thread. A few run at a time and the
-- rest wait in a queue.
--
-- Update:   workspace with the diff and the new tree -> one AI turn -> a
--           verdict on that commit. Approved ones wait for you (or for the
--           guard) to install them; blocked ones are pinned in vimmune.json.
-- Package:  the same for everything that is installed right now. A malicious
--           one is quarantined in vimmune.json and uninstalled.
--
-- One reviewer per plugin means a hostile diff can only argue its own case,
-- and every verdict lands as soon as it is ready.
local Thread = require("vimmune.thread")
local history = require("vimmune.history")
local lazy = require("vimmune.lazy")
local prompt = require("vimmune.prompt")
local provider = require("vimmune.provider")
local status = require("vimmune.status")
local store = require("vimmune.store")
local workspace = require("vimmune.workspace")

local M = {}

---@type vimmune.Thread[] this session's audits, newest first
M.threads = {}
local queue = {} ---@type vimmune.Thread[]
local running = 0
local failures = 0 -- in a row

local function cfg()
  return require("vimmune.config").options
end

-- The audit of this plugin that has not finished yet
---@param name string
---@param kind? "update"|"package"
---@return vimmune.Thread?
function M.auditing(name, kind)
  for _, t in ipairs(M.threads) do
    if t.name == name and (not kind or t.kind == kind) and t:auditing() then
      return t
    end
  end
end

-- This session's last audit of that commit ended without a verdict
---@param name string
---@param kind "update"|"package"
---@param commit? string
function M.failed(name, kind, commit)
  for _, t in ipairs(M.threads) do
    if t.name == name and t.kind == kind and t.commit == commit then
      return t.status == "failed" and not t.verdict
    end
  end
  return false
end

---@return {running: integer, queued: integer}
function M.counts()
  return { running = running, queued = #queue }
end

-- The newest audit of a plugin: a live one, or the last one from history
---@param name string
---@param kind? "update"|"package"
---@return vimmune.Thread?
function M.latest(name, kind)
  for _, t in ipairs(M.threads) do
    if t.name == name and (not kind or t.kind == kind) then
      return t
    end
  end
  for _, e in ipairs(history.list()) do
    if e.name == name and (not kind or e.kind == kind) then
      return M.open(e.id)
    end
  end
end

-- An audit by id, live or read back from history
---@param id string
---@return vimmune.Thread?
function M.open(id)
  for _, t in ipairs(M.threads) do
    if t.id == id then
      return t
    end
  end
  local entry, body = history.load(id)
  return entry and body and Thread.restore(entry, body) or nil
end

-- Changes vimmune.json, or says why it can't: a read-only config folder must
-- not take the audit down with it
---@param fn fun(data: table)
---@return boolean
local function save(fn)
  local ok, err = pcall(store.update, fn)
  if not ok then
    vim.notify("vimmune: could not update vimmune.json: " .. tostring(err), vim.log.levels.ERROR)
  end
  return ok
end

-- Puts an audit in the history. The queue goes on when that can't be written.
---@param thread vimmune.Thread
local function keep(thread)
  local ok, err = pcall(history.record, thread)
  if not ok then
    vim.notify("vimmune: could not save the audit: " .. tostring(err), vim.log.levels.ERROR)
  end
end

local function in_use()
  local ret = {}
  for _, t in ipairs(M.threads) do
    if t.ws and t:active() then
      ret[t.ws] = true
    end
  end
  return ret
end

local function stop_session(thread)
  local session = thread.session
  if session then
    thread.session, thread.listening = nil, nil
    session.stop_session()
  end
end

function M.stop_all()
  queue = {}
  for _, t in ipairs(M.threads) do
    stop_session(t)
  end
end

---@param thread vimmune.Thread
---@param plugin LazyPlugin
---@param id string provider
---@param options table
local function start_session(thread, plugin, id, options)
  -- its totals start at zero, so they go on top of what was spent so far
  thread.spent = { output = thread.usage.output or 0, cost = thread.cost or 0 }
  -- a session that was let go can still have an exit to report
  local me = {}
  thread.listening = me
  local session, err = provider.start_session(id, {
    cwd = thread.ws,
    instructions = prompt.instructions(thread.fence),
    read_dirs = { plugin.dir },
    options = options,
  }, function(ev)
    if thread.listening == me then
      thread:apply(ev)
    end
  end)
  if not session then
    thread:notice("Could not start " .. id .. ": " .. tostring(err), "error")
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

local pump

-- An audit is over: free its place, keep it, and let the next one in
---@param thread vimmune.Thread
---@param state "idle"|"stopped"|"failed"
local function finish(thread, state)
  thread.phase = nil
  thread.status = state
  running = running - 1
  stop_session(thread)
  keep(thread)
  failures = state == "failed" and failures + 1 or 0
  if failures >= 2 and #queue > 0 then
    -- logged out, out of quota, offline: the rest would fail the same way
    local dropped = queue
    queue, failures = {}, 0
    for _, t in ipairs(dropped) do
      t.status = "stopped"
      t:notice("Not started: the audits before it kept failing.", "warn")
    end
    vim.notify(
      ("vimmune: two audits failed in a row, so %d more were not started. Open :Vimmune to see why."):format(#dropped),
      vim.log.levels.ERROR
    )
  end
  thread:changed()
  status.changed()
  pump()
end

---@param thread vimmune.Thread
local function begin(thread)
  local plugin = lazy.get(thread.name)
  thread.provider = cfg().provider
  -- an audit keeps the model it started with, even if the picker changes it
  thread.options = vim.deepcopy(provider.options(thread.provider))
  thread.started = vim.uv.now()
  thread.fence = prompt.fence()
  if not plugin then
    thread:notice(thread.name .. " is not in your config anymore.", "error")
    return finish(thread, "failed")
  end
  if thread.kind == "package" then
    -- it may have been updated while this one was in the queue
    thread.commit = lazy.commit(plugin)
  end
  thread.ws = workspace.create(thread.id, in_use())
  thread:set_phase(thread.kind == "update" and "Collecting the diff" or "Listing every file", "preparing")
  status.changed()

  local function review(err, title, text)
    if thread.stopping then
      thread:notice("Stopped.", "warn")
      return finish(thread, "stopped")
    end
    if err then
      thread:notice("Could not collect what to review, so nothing was: " .. err, "error")
      return finish(thread, "failed")
    end
    if not start_session(thread, plugin, thread.provider, thread.options) then
      return finish(thread, "failed")
    end
    thread:set_phase("Reviewing")
    send(thread, "audit", ("%s · %.1f KB"):format(title, #text / 1024), text)
  end

  if thread.kind == "update" then
    local u = thread.update
    workspace.prepare_update(thread.ws, u, function(err)
      thread.signals = u.signals
      local earlier = store.read().pinned[thread.name]
      local budget = cfg().inline_diff_kb * 1024
      review(err, "Audit this update", not err and prompt.update(u, thread.ws, budget, thread.fence, earlier) or nil)
    end)
  else
    workspace.prepare_scan(thread.ws, thread.name, plugin.dir, function(err, inv)
      thread.signals = inv and inv.signals
      local pinned = store.read().pinned[thread.name]
      local why = pinned and pinned.summary
      review(err, "Audit the whole package", inv and prompt.package(plugin, thread.commit, inv, thread.fence, why))
    end)
  end
end

pump = function()
  while running < math.max(1, cfg().parallel) and #queue > 0 do
    running = running + 1
    begin(table.remove(queue, 1))
  end
end

-- Queues one audit per plugin and returns their threads. A plugin whose audit
-- is still going keeps that one.
---@param names string[]
---@param kind "update"|"package"
---@return vimmune.Thread[]
function M.start(names, kind)
  lazy.ensure()
  local threads = {}
  for _, name in ipairs(names) do
    local thread = M.auditing(name, kind)
    local installed, update = lazy.installed[name], lazy.updates[name]
    if not thread and installed and (kind == "package" or update) then
      thread = Thread.new(kind, name, cfg().provider)
      if kind == "update" then
        -- its own copy: a refresh replaces the list while the audit runs
        thread.update = vim.tbl_extend("force", {}, update)
      end
      thread.commit = kind == "update" and update.to or installed.commit
      thread.hold = #names > 1
      table.insert(M.threads, 1, thread)
      queue[#queue + 1] = thread
    end
    threads[#threads + 1] = thread
  end
  pump()
  status.changed()
  return threads
end

---@param thread vimmune.Thread
---@param turn vimmune.Turn
function M.on_turn(thread, turn)
  if turn.purpose == "chat" then
    stop_session(thread)
    thread.phase = nil
    keep(thread)
    return thread:changed()
  end
  if turn.state == "interrupted" then
    return finish(thread, "stopped")
  elseif turn.state ~= "completed" then
    thread:notice("The audit did not finish, so there is no verdict.", "error")
    return finish(thread, "failed")
  end
  local plugin = lazy.get(thread.name)
  if thread.kind == "package" and plugin and lazy.commit(plugin) ~= thread.commit then
    thread:notice("The plugin changed while it was being read, so this verdict counts for nothing. Audit it again.", "warn")
    return finish(thread, "stopped")
  end
  local verdicts, err = prompt.parse(thread:turn_text(turn), { thread.name }, thread.fence)
  local v = verdicts and verdicts[thread.name]
  if not v then
    if not turn.retried and thread.session then
      return send(
        thread,
        "audit",
        "Ask for the verdict block",
        ("Your reply has no valid verdict for %s (%s). Reply with only the ```%s block now."):format(
          thread.name,
          err or "its entry is missing",
          thread.fence
        ),
        { retried = true }
      )
    end
    thread:notice("The reviewer gave no usable verdict, so this counts as not audited.", "error")
    return finish(thread, "failed")
  end
  -- a pass that follows a block on the same commit has to say so
  local before = history.find(thread.name, thread.commit, thread.update and thread.update.from)
  thread.verdict = v
  if v.verdict == "block" then
    if thread.kind == "update" then
      M.pin(thread)
    else
      M.condemn(thread)
    end
  else
    if before and before.verdict == "block" then
      v.summary = ("Passed on a second audit; the one before (%s, %s) blocked it. %s"):format(
        os.date("%Y-%m-%d", before.time),
        before.model or before.provider,
        v.summary
      )
    end
    if thread.kind == "update" then
      M.unpin(thread)
    end
  end
  finish(thread, "idle")
end

-- What vimmune.json keeps about a verdict
local function record(thread, extra)
  local v = thread.verdict
  local findings = {}
  for i, f in ipairs(v.findings) do
    if i <= 10 and type(f) == "table" then
      findings[i] = {
        severity = f.severity,
        category = f.category,
        file = f.file,
        line = tonumber(f.line),
        detail = f.detail,
      }
    end
  end
  return vim.tbl_extend("force", {
    risk = v.risk,
    summary = v.summary,
    findings = #findings > 0 and findings or nil,
    provider = thread.provider,
    model = thread.model,
    date = os.date("%Y-%m-%d"),
  }, extra)
end

-- Holds a plugin where it is: for lazy's next starts through vimmune.spec,
-- and for the rest of this session
---@param thread vimmune.Thread
function M.pin(thread)
  local plugin = lazy.get(thread.name)
  if not plugin then
    return
  end
  -- installed without waiting for this, maybe along with newer commits
  local at = lazy.commit(plugin)
  local late = at ~= thread.update.from
  save(function(data)
    data.allowed[thread.name] = nil
    data.pinned[thread.name] = record(thread, {
      source = lazy.source(plugin),
      commit = thread.update.from,
      blocked = thread.update.to,
      installed = late and at or nil,
    })
  end)
  lazy.pin(plugin)
  lazy.refresh()
  if late then
    thread:notice("Blocked, and already installed. Press X to go back to the version before it.", "error")
    return vim.notify(
      ("vimmune: %s was blocked, and you already installed it. Open :Vimmune and press X to go back."):format(thread.name),
      vim.log.levels.ERROR
    )
  end
  thread:notice("Blocked. lazy keeps the version you have; press s to audit that one too.", "warn")
end

-- A newer audit passed the commit an earlier one blocked
---@param thread vimmune.Thread
function M.unpin(thread)
  local pinned = store.read().pinned[thread.name]
  if not pinned or pinned.blocked ~= thread.commit then
    return
  end
  save(function(data)
    data.pinned[thread.name] = nil
  end)
  local plugin = lazy.get(thread.name)
  if plugin then
    plugin.pin = lazy.pinned_by_you(plugin)
  end
  lazy.refresh()
end

-- A whole package came out malicious. The scan of one plugin acts on it right
-- away; when many run at once a wrong verdict could take out plugins nobody is
-- watching, so those wait for you.
---@param thread vimmune.Thread
function M.condemn(thread)
  if thread.hold or not cfg().auto_uninstall then
    return thread:notice("Looks malicious. Press X to quarantine and uninstall it.", "error")
  end
  M.quarantine(thread)
end

---@param thread vimmune.Thread a package audit that ended in a block
function M.quarantine(thread)
  local name = thread.name
  local plugin = lazy.get(name)
  if not plugin then
    return
  end
  -- without the record lazy would install it again right away
  if
    not save(function(data)
      data.pinned[name] = nil
      data.quarantined[name] = record(thread, { source = lazy.source(plugin), commit = thread.commit })
    end)
  then
    return thread:notice("Looks malicious, and it could not be quarantined: vimmune.json can't be written.", "error")
  end
  thread:notice("Uninstalling " .. name .. "…", "warn")
  lazy.uninstall(plugin, function(ok, err)
    lazy.refresh()
    if ok then
      thread:notice(
        "Uninstalled and quarantined in vimmune.json, so lazy will not install it again. Remove it from your config, and restart Neovim: code it already loaded is still running.",
        "error"
      )
    else
      thread:notice("Quarantined, but it could not be uninstalled: " .. tostring(err), "error")
    end
    keep(thread)
    status.changed()
  end)
end

-- Installs pending updates that may go in, at exactly the audited commits
---@param names string[]
---@param note? string added to the one message at the end
---@param cb? fun() when it is over, also when there was nothing to install
function M.install(names, note, cb)
  cb = cb or function() end
  -- your specs or another Neovim may have moved things since the last look
  lazy.refresh()
  local data, list = store.read(), {}
  for _, name in ipairs(names) do
    local u = lazy.updates[name]
    if u and status.update(u, data).go then
      list[#list + 1] = u
    end
  end
  if #list == 0 then
    if note then
      vim.notify("vimmune: nothing was updated. " .. note, vim.log.levels.WARN)
    end
    return cb()
  end
  -- an approval releases an earlier pin; what you released stays on record
  local function clears(d, u)
    return d.pinned[u.name] or d.allowed[u.name] and d.allowed[u.name] ~= u.to
  end
  if vim.iter(list):any(function(u)
    return clears(data, u)
  end) then
    save(function(d)
      for _, u in ipairs(list) do
        d.allowed[u.name] = d.allowed[u.name] == u.to and u.to or nil
        d.pinned[u.name] = nil
      end
    end)
  end
  for _, u in ipairs(list) do
    status.updating[u.name] = true
  end
  status.changed()
  lazy.apply(list, function(results)
    lazy.refresh()
    local failed = {}
    for _, r in ipairs(results) do
      status.updating[r.name] = nil
      if not r.ok then
        failed[#failed + 1] = "- " .. r.name .. ": " .. tostring(r.error)
      end
    end
    local done = #results - #failed
    vim.notify(
      ("vimmune: updated %d plugin%s"):format(done, done == 1 and "" or "s")
        .. (note and (". " .. note) or "")
        .. (#failed > 0 and ("\nFailed:\n" .. table.concat(failed, "\n")) or ""),
      #failed > 0 and vim.log.levels.ERROR or note and vim.log.levels.WARN or vim.log.levels.INFO
    )
    status.changed()
    cb()
  end)
end

-- Puts back the version before a blocked update that got installed anyway
---@param name string
function M.go_back(name)
  local plugin, entry = lazy.get(name), status.package(name).entry
  if not (plugin and entry and entry.from) then
    return
  end
  status.updating[name] = true
  status.changed()
  lazy.apply({ { name = name, plugin = plugin, to = entry.from } }, function(results)
    status.updating[name] = nil
    plugin = lazy.get(name)
    if plugin and store.read().pinned[name] then
      lazy.pin(plugin)
    end
    lazy.refresh()
    local r = results[1]
    vim.notify(
      r.ok and ("vimmune: %s is back at %s. Restart Neovim: what it already loaded is still running."):format(name, entry.from:sub(1, 7))
        or ("vimmune: could not go back: " .. tostring(r.error)),
      r.ok and vim.log.levels.WARN or vim.log.levels.ERROR
    )
    status.changed()
  end)
end

-- A follow-up question, on any audit: a live one or one from history
---@param thread vimmune.Thread
---@param text string
function M.ask(thread, text)
  if thread:active() then
    return vim.notify("vimmune: wait for the reviewer to finish", vim.log.levels.WARN)
  end
  local plugin = lazy.get(thread.name)
  if not plugin then
    return vim.notify("vimmune: " .. thread.name .. " is not in your config anymore", vim.log.levels.WARN)
  end
  if not vim.tbl_contains(M.threads, thread) then
    table.insert(M.threads, thread)
  end
  local full = prompt.followup(thread, text)
  -- the thread keeps the model that gave the verdict; this one only answers
  local id = cfg().provider
  thread.fence = thread.fence or prompt.fence()
  if not (thread.ws and vim.uv.fs_stat(thread.ws)) then
    thread.ws = workspace.create(thread.id, in_use())
  end
  if not start_session(thread, plugin, id, vim.deepcopy(provider.options(id))) then
    return
  end
  thread:request("chat", text, text)
  thread.session.send_turn(full)
end

---@param thread vimmune.Thread
function M.stop(thread)
  if thread.status == "queued" then
    queue = vim.tbl_filter(function(t)
      return t ~= thread
    end, queue)
    thread.status = "stopped"
    thread:notice("Taken out of the queue.", "warn")
    status.changed()
  elseif thread.status == "preparing" then
    -- begin() sees this when the workspace is ready
    thread.stopping = true
    thread:set_phase("Stopping")
  elseif thread.turn and thread.session then
    -- its exit comes back as an interrupted turn
    thread.session.stop_session()
    thread:set_phase("Stopping")
  end
end

-- Undoes a block or a quarantine. The blocked commit is remembered as allowed,
-- so the next audit does not simply block it again. A block can be in the
-- history alone: vimmune.json is yours to edit, and git's to revert.
---@param name string
function M.release(name)
  lazy.ensure()
  local u = lazy.updates[name]
  local blocked = u and status.update(u).state == "blocked" and u.to
  local found
  local saved = save(function(data)
    local pin = data.pinned[name]
    found = blocked or pin or data.quarantined[name]
    if blocked or pin then
      data.allowed[name] = blocked or pin.blocked
    end
    data.pinned[name], data.quarantined[name] = nil, nil
  end)
  if not saved then
    return
  elseif not found then
    return vim.notify("vimmune: " .. name .. " is not blocked or quarantined", vim.log.levels.WARN)
  end
  local plugin = lazy.get(name)
  if plugin then
    plugin.pin = false
  end
  pcall(require("lazy.core.plugin").load)
  lazy.refresh()
  status.changed()
  vim.notify("vimmune: released " .. name .. ". lazy can update or install it again.", vim.log.levels.INFO)
end

return M
