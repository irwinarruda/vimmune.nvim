-- The hub: pending updates on top, every other installed plugin below, so a
-- plugin has exactly one row; and a second tab with every past audit. From
-- here you audit one plugin, a selection or everything, and open the thread of
-- any audit.
local D = require("vimmune.ui.draw")
local history = require("vimmune.history")
local lazy = require("vimmune.lazy")
local status = require("vimmune.status")
local store = require("vimmune.store")

local M = {} ---@type vimmune.Page

local api = vim.api

local TABS = { "plugins", "history" }

local S = {
  buf = nil, ---@type integer?
  tab = "plugins", ---@type "plugins"|"history"
  open = {}, ---@type table<string, boolean> rows unfolded, by key
  selected = {}, ---@type table<string, boolean> plugins
  spin = "",
}

local function cfg()
  return require("vimmune.config").options
end

local function ui()
  return require("vimmune.ui")
end

local function review()
  return require("vimmune.review")
end

---@param opts {tab?: string, focus?: string}
function M.enter(opts)
  if opts.tab and opts.tab ~= S.tab then
    S.tab, S.selected, M.rows = opts.tab, {}, nil
  end
  if opts.focus and S.tab == "plugins" then
    S.open[opts.focus] = true
  end
end

-- Rows ----------------------------------------------------------------------

---@class vimmune.HubRow
---@field key string
---@field name string plugin
---@field kind "update"|"package" what `a` audits
---@field section? string
---@field status vimmune.Status
---@field middle table[] chunks after the name
---@field entry? table the verdict to unfold
---@field id? string history entry

-- What a running audit is doing right now
local function activity(name, kind)
  local thread = review().auditing(name, kind)
  if not thread or thread.status == "queued" then
    return nil
  end
  for i = #thread.items, 1, -1 do
    local item = thread.items[i]
    if item.kind == "tool" then
      return (item.title or "") .. " " .. vim.fn.fnamemodify(item.detail or "", ":t")
    elseif item.kind == "reasoning" then
      return "Thinking"
    elseif item.kind == "message" then
      return "Writing its verdict"
    end
  end
  return thread.phase
end

-- A plugin with a pending update
local function update_row(name, data, wide)
  local u = lazy.updates[name]
  local s = status.update(u, data)
  local middle = {}
  if wide then
    middle = { { D.short(u.from), "VimmuneCommit" }, { " → ", "VimmuneDim" }, { D.short(u.to) .. "  ", "VimmuneCommit" } }
  end
  -- unfolded, the whole summary is right below
  local summary = s.entry and not S.open[name] and s.entry.summary or ""
  middle[#middle + 1] = { activity(name, "update") or summary, "VimmuneDim" }
  return { key = name, name = name, kind = "update", section = "Updates", status = s, middle = middle, entry = s.entry }
end

-- A plugin as it is installed, or one in quarantine
local function package_row(name, data, wide)
  local p, q = lazy.installed[name], data.quarantined[name]
  local s = status.package(name, data)
  local middle = {}
  if wide then
    middle[1] = { D.short(p and p.commit or q and q.commit) .. "  ", "VimmuneCommit" }
  end
  local text = activity(name, "package") or ""
  if text == "" and s.entry then
    local e = s.entry
    text = (e.kind == "update" and "last update, " or "whole package, ") .. (e.time and D.when(e.time) or e.date or "")
  end
  middle[#middle + 1] = { text, "VimmuneDim" }
  return { key = name, name = name, kind = "package", section = "Installed", status = s, middle = middle, entry = s.entry }
end

local function live_row(t)
  local queued = t.status == "queued"
  return {
    key = t.id,
    id = t.id,
    name = t.name,
    kind = t.kind,
    status = {
      icon = queued and cfg().ui.icons.wait or "spin",
      hl = queued and "VimmuneDim" or "VimmuneInfo",
      label = queued and "queued" or "auditing",
      busy = true,
    },
    middle = { { t.kind == "update" and "update" or "whole package", "VimmuneDim" } },
  }
end

---@param e vimmune.Entry
local function history_row(e, wide)
  local icons = cfg().ui.icons
  local ok, blocked = e.verdict == "approve", e.verdict == "block"
  local middle = { { D.pad(D.when(e.time), 13), "VimmuneDim" } }
  if wide then
    local commits = e.kind == "update" and (D.short(e.from) .. " → " .. D.short(e.to)) or D.short(e.to)
    middle[#middle + 1] = { D.pad(commits, 19), "VimmuneCommit" }
  end
  middle[#middle + 1] = { e.kind == "update" and "update" or "whole package", "VimmuneDim" }
  return {
    key = e.id,
    id = e.id,
    name = e.name,
    kind = e.kind,
    status = {
      icon = ok and icons.ok or blocked and icons.alert or icons.failed,
      hl = ok and "VimmuneOk" or blocked and "VimmuneError" or "VimmuneWarn",
      label = ok and "passed" or blocked and ("blocked · " .. (e.risk or "?")) or "no verdict",
    },
    middle = middle,
    entry = e.verdict and e or nil,
  }
end

---@param wide boolean room for commit hashes
---@return vimmune.HubRow[]
local function rows_of(tab, wide)
  local rows = {}
  if tab == "plugins" then
    local data = store.read()
    for _, name in ipairs(lazy.names(lazy.updates)) do
      rows[#rows + 1] = update_row(name, data, wide)
    end
    local rest = {}
    for name in pairs(vim.tbl_extend("keep", {}, lazy.installed, data.quarantined)) do
      rest[name] = not lazy.updates[name] or nil
    end
    for _, name in ipairs(lazy.names(rest)) do
      rows[#rows + 1] = package_row(name, data, wide)
    end
    return rows
  end
  -- in the order they run
  local threads = review().threads
  for i = #threads, 1, -1 do
    if threads[i]:auditing() then
      rows[#rows + 1] = live_row(threads[i])
    end
  end
  for _, e in ipairs(history.list()) do
    rows[#rows + 1] = history_row(e, wide)
  end
  return rows
end

-- Page ----------------------------------------------------------------------

local EMPTY = {
  plugins = { "No plugins here.", "Only git plugins managed by lazy.nvim can be audited." },
  history = { "No audits yet.", "a on any plugin starts one." },
}

local function header(L)
  local counts = {
    plugins = vim.tbl_count(lazy.installed),
    history = #history.list(),
  }
  local tabs = { { " " } }
  for i, tab in ipairs(TABS) do
    local hl = tab == S.tab and "VimmuneTabActive" or "VimmuneTab"
    tabs[#tabs + 1] = { " " .. i, { hl, "VimmuneKey" } }
    tabs[#tabs + 1] = { (" %s (%d) "):format(tab:sub(1, 1):upper() .. tab:sub(2), counts[tab]), hl }
    tabs[#tabs + 1] = { " " }
  end
  local id = cfg().provider
  L:align_right(L:add(tabs), ui().model_chunks(require("vimmune.provider").options(id), id))
  local n = review().counts()
  local right
  if require("vimmune.guard").checking() then
    right = { S.spin .. " checking for updates ", "VimmuneInfo" }
  elseif vim.tbl_count(S.selected) > 0 then
    right = { vim.tbl_count(S.selected) .. " selected ", "VimmuneTitle" }
  elseif n.running > 0 then
    right = { S.spin .. " " .. n.running .. " auditing" .. (n.queued > 0 and (", " .. n.queued .. " queued") or "") .. " ", "VimmuneInfo" }
  end
  L:align_right(L:add({}), right and { right } or {})
end

-- The audit a row shows. A plugin can have two at once, and the installed
-- version can still be under the audit of its update.
local function auditing(row)
  return review().auditing(row.name, row.kind) or review().auditing(row.name)
end

local function details(L, row)
  local meta = { key = row.key, row = row }
  local indent = 7
  if row.entry then
    D.verdict(L, row.entry, indent, meta)
  end
  local thread = S.tab ~= "history" and auditing(row)
  local u = thread and thread.update
  D.commits(L, u and u.commits, indent, meta)
  D.signals(L, thread and thread.signals, indent, meta)
  local hint
  if row.status.busy then
    hint = "<CR> watches the audit"
  elseif row.status.state == "malicious" then
    hint = "<CR> opens the audit · X quarantines and uninstalls it"
  elseif row.status.state == "blocked" and row.kind == "package" then
    hint = "<CR> opens the audit · X goes back to the version before it"
  elseif row.status.state == "blocked" then
    hint = "<CR> opens the audit · s audits the installed version · R releases it"
  elseif row.status.state == "quarantined" then
    hint = "R releases it, so lazy can install it again"
  elseif row.entry or row.id or row.status.state == "failed" then
    hint = "<CR> opens the audit"
  else
    hint = row.kind == "update" and "a audits this update" or "a audits the whole package"
  end
  L:add({ { string.rep(" ", indent) .. hint, "VimmuneDim" } }, meta)
end

---@param width integer
---@param spin string
function M.build(width, spin)
  S.spin = spin
  local L = D.Lines.new(width)
  header(L)
  local rows = rows_of(S.tab, width >= 90)
  if #rows == 0 then
    local text = EMPTY[S.tab]
    L:add({ { "   " .. text[1] } })
    L:add({ { "   " .. text[2], "VimmuneDim" } })
    return L
  end
  local name_w = 0
  for _, row in ipairs(rows) do
    name_w = math.max(name_w, api.nvim_strwidth(row.name))
  end
  name_w = math.min(name_w, math.floor(width * 0.35))
  local section
  for _, row in ipairs(rows) do
    if row.section ~= section then
      -- like :Lazy's own sections
      section = row.section
      local n = 0
      for _, r in ipairs(rows) do
        n = n + (r.section == section and 1 or 0)
      end
      L:blank()
      L:add({ { " " .. section, "VimmuneSection" }, { (" (%d)"):format(n), "VimmuneDim" } })
    end
    local s = row.status
    local selected = S.tab ~= "history" and S.selected[row.name]
    local chunks = {
      { selected and " ▌" or "  ", "VimmuneKey" },
      { S.open[row.key] and "▾ " or "▸ ", "VimmuneDim" },
      { (s.icon == "spin" and spin or s.icon) .. " ", s.hl },
      { D.pad(D.clip(row.name, name_w), name_w) .. "  ", selected and "VimmuneSelected" or nil },
    }
    vim.list_extend(chunks, row.middle)
    -- the state keeps its place at the right; the middle gives way
    D.fit(chunks, width - api.nvim_strwidth(s.label) - 2)
    local l = L:add(chunks, { key = row.key, row = row })
    L:align_right(l, { { s.label .. " ", s.hl } })
    if S.open[row.key] then
      details(L, row)
    end
  end
  return L
end

function M.footer()
  local n = vim.tbl_count(S.selected)
  if S.tab == "history" then
    return { { "<CR>", "open audit" }, { "<Tab>", "details" }, { "1", "plugins" } }
  elseif n > 0 then
    local ups = vim.tbl_count(vim.tbl_filter(function(name)
      return lazy.updates[name] ~= nil
    end, vim.tbl_keys(S.selected)))
    local keys = { { "a", "audit " .. n }, { "<Space>", "select" }, { "<Esc>", "clear" } }
    if ups > 0 then
      table.insert(keys, 2, { "u", "update " .. ups })
    end
    return keys
  end
  return {
    { "<CR>", "open audit" },
    { "<Tab>", "details" },
    { "a", "audit" },
    { "u", "update" },
    { "<Space>", "select" },
    { "U", "update all" },
    { "m", "model" },
    { "C", "check" },
  }
end

function M.busy()
  return require("vimmune.guard").checking() or review().counts().running > 0
end

function M.first_row()
  for l = 1, api.nvim_buf_line_count(M.buf()) do
    if M.rows and M.rows[l] then
      return l
    end
  end
end

-- Actions -------------------------------------------------------------------

---@return vimmune.HubRow?
local function current()
  return ui().row().row
end

-- Rows a visual selection covers, or just the one under the cursor
---@return vimmune.HubRow[]
local function covered()
  local from, to = vim.fn.line("v"), vim.fn.line(".")
  if vim.fn.mode():lower() ~= "v" then
    from = to
  else
    api.nvim_feedkeys(vim.keycode("<Esc>"), "n", false)
  end
  local rows, seen = {}, {}
  for l = math.min(from, to), math.max(from, to) do
    local row = (M.rows or {})[l] and M.rows[l].row
    if row and not seen[row.key] then
      seen[row.key] = true
      rows[#rows + 1] = row
    end
  end
  return rows
end

-- What a key acts on: the selection, else the visual range, else the row
---@return string[]
local function targets()
  if S.tab == "plugins" and next(S.selected) then
    return lazy.names(S.selected)
  end
  local names = {}
  for _, row in ipairs(covered()) do
    if not vim.tbl_contains(names, row.name) then
      names[#names + 1] = row.name
    end
  end
  return names
end

-- Starts audits: updates for the plugins that have one, the whole package for
-- the rest, or `kind` for all of them
---@param names string[]
---@param kind? "update"|"package"
local function audit(names, kind)
  local updates, packages = {}, {}
  for _, name in ipairs(names) do
    local list = (kind or lazy.updates[name] and "update" or "package") == "update" and updates or packages
    list[#list + 1] = name
  end
  local function go()
    S.selected = {}
    local started = #review().start(updates, "update") + #review().start(packages, "package")
    if started == 0 then
      vim.notify("vimmune: nothing to audit there", vim.log.levels.INFO)
    end
    ui().render()
  end
  -- a whole package is a lot of reading; many of them deserve a second thought
  if #packages > 5 then
    return require("vimmune.ui.confirm").open({
      title = ("Audit %d whole packages?"):format(#packages),
      lines = {
        { { ("  One review each, %d at a time. This takes a while"):format(cfg().parallel) } },
        { { ("  and uses your %s quota."):format(require("vimmune.provider").get(cfg().provider).label) } },
      },
      choices = { { key = "a", label = "Audit them", run = go } },
    })
  end
  go()
end

local function open_thread()
  local row = current()
  if not row then
    return
  end
  local thread
  if row.id then
    thread = review().open(row.id)
  else
    -- the verdict on the row may come from an older audit than the last one
    thread = review().auditing(row.name, row.kind)
      or (row.entry and row.entry.id and review().open(row.entry.id))
      or review().latest(row.name, row.kind)
  end
  if thread then
    return ui().thread(thread)
  end
  S.open[row.key] = true
  ui().render()
  vim.notify("vimmune: " .. row.name .. " has no audit yet. Press a to start one.", vim.log.levels.INFO)
end

local function toggle()
  local row = current()
  if row then
    S.open[row.key] = not S.open[row.key]
    ui().render()
    api.nvim_win_set_cursor(0, { ui().find(row.key), 0 })
  end
end

local function select_rows()
  if S.tab ~= "plugins" then
    return
  end
  local rows = covered()
  local on = #rows > 1 or rows[1] and not S.selected[rows[1].name]
  for _, row in ipairs(rows) do
    S.selected[row.name] = on or nil
  end
  ui().render()
  if #rows == 1 then
    -- ready for the next one, like most pickers
    for l = api.nvim_win_get_cursor(0)[1] + 1, api.nvim_buf_line_count(0) do
      if M.rows[l] and M.rows[l].key ~= rows[1].key then
        return api.nvim_win_set_cursor(0, { l, 0 })
      end
    end
  end
end

-- Every plugin of the section under the cursor, or none of them
local function select_section()
  local here = current()
  if S.tab ~= "plugins" or not here then
    return
  end
  local names, all = {}, true
  for _, r in pairs(M.rows) do
    if r.row and r.row.section == here.section and r.row.status.state ~= "quarantined" then
      names[r.row.name] = true
      all = all and S.selected[r.row.name] == true
    end
  end
  for name in pairs(names) do
    S.selected[name] = not all or nil
  end
  ui().render()
end

---@param tab string
local function set_tab(tab)
  if tab ~= S.tab then
    M.enter({ tab = tab })
    ui().render()
    local line = M.first_row()
    api.nvim_win_set_cursor(0, { line or 1, 0 })
  end
end

local function step_tab(dir)
  local i = vim.fn.index(TABS, S.tab)
  set_tab(TABS[(i + dir) % #TABS + 1])
end

-- X: takes bad code off the disk, whichever way that is
---@param name string
function M.quarantine(name)
  local s = status.package(name)
  if s.state == "blocked" then
    return require("vimmune.ui.confirm").open({
      title = "Go back to " .. D.short(s.entry.from) .. "?",
      lines = { { { "  The version of " .. name .. " before the blocked update." } } },
      choices = {
        {
          key = "x",
          label = "Go back",
          run = function()
            review().go_back(name)
          end,
        },
      },
    })
  end
  -- the audit that found it, which a later one without a verdict does not undo
  local thread = s.state == "malicious" and review().open(s.entry.id)
  if not thread then
    return vim.notify("vimmune: nothing bad is installed there", vim.log.levels.INFO)
  end
  require("vimmune.ui.confirm").open({
    title = "Quarantine " .. name .. "?",
    lines = {
      { { "  Deletes it from disk, and lazy will not install it again" } },
      { { "  until you release it (R)." } },
    },
    choices = {
      {
        key = "x",
        label = "Quarantine and uninstall",
        hl = "VimmuneError",
        run = function()
          review().quarantine(thread)
        end,
      },
    },
  })
end

-- What R would undo right now
---@param name string
---@return table? entry, boolean quarantined, string? commit
local function decision(name)
  local data, u = store.read(), lazy.updates[name]
  local entry = data.quarantined[name]
  if entry then
    return entry, true, entry.commit
  end
  local s = u and status.update(u, data)
  if s and s.state == "blocked" then
    return s.entry, false, u.to
  end
  entry = data.pinned[name]
  return entry, false, entry and entry.blocked
end

---@param name string
function M.release(name)
  local entry, quarantined, commit = decision(name)
  if not entry then
    return vim.notify("vimmune: " .. name .. " is not blocked or quarantined", vim.log.levels.INFO)
  end
  local lines = {}
  for i, line in ipairs(D.wrap(entry.summary or "", 60)) do
    lines[i] = { { "  " .. line } }
  end
  require("vimmune.ui.confirm").open({
    title = "Release " .. name .. "?",
    lines = lines,
    choices = {
      {
        key = "r",
        label = quarantined and "Let lazy install it again" or "Allow this update anyway",
        hl = "VimmuneWarn",
        run = function()
          local _, still, now = decision(name)
          if still ~= quarantined or now ~= commit then
            return M.release(name) -- another verdict came in: show that one
          end
          review().release(name)
        end,
      },
    },
  })
end

local HELP = {
  { "<CR>", "open the audit, live or finished" },
  { "<Tab>", "unfold the verdict here" },
  { "a", "audit: the update if there is one, else the whole package" },
  { "s", "audit the installed version" },
  { "A", "audit every update that has no verdict" },
  { "u", "update to the audited commit" },
  { "U", "update everything" },
  { "<Space>", "select; a, s and u then act on the selection" },
  { "V", "or select lines, then a, s or u" },
  { "*", "select the whole section, or none of it" },
  { "<C-c>", "stop the audit under the cursor" },
  { "d", "open the diff" },
  { "R", "release a blocked or quarantined plugin" },
  { "X", "uninstall a malicious package, or undo a blocked update" },
  { "C", "check for updates" },
  { "m", "pick the model" },
  { "1 2, gt gT", "plugins, history" },
  { "q", "close; audits keep running" },
}

local function keymaps()
  local guard = require("vimmune.guard")
  local close = {
    function()
      ui().close()
    end,
    "Close",
  }
  local maps = {
    q = close,
    ["<Esc>"] = {
      function()
        if next(S.selected) then
          S.selected = {}
          return ui().render()
        end
        ui().close()
      end,
      "Clear the selection, or close",
    },
    ["<CR>"] = { open_thread, "Open the thread" },
    ["<Tab>"] = { toggle, "Details" },
    za = { toggle, "Details" },
    ["<Space>"] = { select_rows, "Select" },
    ["*"] = { select_section, "Select the section" },
    a = {
      function()
        local row = current()
        audit(targets(), S.tab == "history" and row and row.kind or nil)
      end,
      "Audit",
    },
    A = {
      function()
        audit(guard.split().todo, "update")
      end,
      "Audit every update",
    },
    s = {
      function()
        audit(targets(), "package")
      end,
      "Audit the installed version",
    },
    u = {
      function()
        local names = targets()
        if #names > 0 then
          S.selected = {}
          guard.request("update", names)
        end
      end,
      "Update",
    },
    U = {
      function()
        guard.request("update")
      end,
      "Update everything",
    },
    d = {
      function()
        local row = current()
        local e = row and (row.id and row.entry or lazy.updates[row.name] or row.entry)
        ui().diff(row and row.name or "", e and e.from, e and e.to)
      end,
      "Diff",
    },
    ["<C-c>"] = {
      function()
        local row = current()
        local thread = row and (row.id and review().open(row.id) or auditing(row))
        if thread and thread:active() then
          review().stop(thread)
        end
      end,
      "Stop",
    },
    R = {
      function()
        local row = current()
        if row then
          M.release(row.name)
        end
      end,
      "Release",
    },
    X = {
      function()
        local row = current()
        if row then
          M.quarantine(row.name)
        end
      end,
      "Quarantine",
    },
    C = {
      function()
        guard.fetch(nil, function() end)
      end,
      "Check for updates",
    },
    m = {
      function()
        require("vimmune.ui.picker").open()
      end,
      "Pick the model",
    },
    gt = {
      function()
        step_tab(1)
      end,
      "Next tab",
    },
    gT = {
      function()
        step_tab(-1)
      end,
      "Previous tab",
    },
    ["?"] = {
      function()
        ui().help(HELP)
      end,
      "Keys",
    },
  }
  for i, tab in ipairs(TABS) do
    maps[tostring(i)] = {
      function()
        set_tab(tab)
      end,
      "Tab " .. tab,
    }
  end
  return maps
end

function M.buf()
  -- :bdelete only unloads it, and takes the keys with it
  if not (S.buf and api.nvim_buf_is_loaded(S.buf)) then
    local maps = keymaps()
    S.buf = D.buffer("vimmune", maps)
    for _, lhs in ipairs({ "<Space>", "a", "s", "u" }) do
      vim.keymap.set("x", lhs, maps[lhs][1], { buffer = S.buf, nowait = true, silent = true, desc = maps[lhs][2] })
    end
  end
  return S.buf
end

return M
