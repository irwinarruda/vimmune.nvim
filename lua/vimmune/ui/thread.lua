-- The thread page: one audit, drawn live or read back from history.
--
-- Top to bottom: what is audited and by whom, the conversation (your request,
-- thinking, files opened, the reviewer's replies, notices) and the verdict.
-- Requests, thinking and tool calls fold with <Tab>. Markdown in replies is
-- highlighted by Neovim's markdown parser; the rest is drawn with extmarks.
local D = require("vimmune.ui.draw")

local M = { follow = true } ---@type vimmune.Page

local api = vim.api

local S = {
  buf = nil, ---@type integer?
  thread = nil, ---@type vimmune.Thread?
  open = false, -- the subject row is unfolded
  spin = "",
  hooked = setmetatable({}, { __mode = "k" }),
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

local function spin()
  return S.spin
end

local function relpath(thread, path)
  if type(path) ~= "string" then
    return path
  end
  if thread.ws then
    -- anywhere in it: a search reads "pattern in /tmp/…/tree"
    path = path:gsub(vim.pesc(thread.ws .. "/"), "")
  end
  return (path:gsub("^" .. vim.pesc(vim.env.HOME or "~"), "~"))
end

local function is_open(item)
  if item.open ~= nil then
    return item.open
  end
  if item.kind == "reasoning" then
    local mode = cfg().ui.thinking
    if mode == "open" then
      return true
    elseif mode == "closed" then
      return false
    end
    return item.status == "running"
  end
  return false
end

local function gutter_lines(L, item, text, width, hl, limit)
  local lines = D.wrap(text, width - 6)
  local first = 1
  if limit and #lines > limit then
    first = #lines - limit + 1
    L:add({ { "    ┊ … " .. (first - 1) .. " earlier lines", "VimmuneDim" } }, { key = item.key, item = item })
  end
  for i = first, #lines do
    L:add({ { "    │ ", "VimmuneGutter" }, { lines[i], hl } }, { key = item.key, item = item })
  end
end

local function item_lines(L, thread, item, width)
  local open = is_open(item)
  local arrow = open and "▾ " or "▸ "
  local elapsed = item.ended and D.duration(item.ended - item.started) or D.duration(vim.uv.now() - item.started)

  if item.kind == "request" then
    L:blank()
    L:add({ { " " .. arrow, "VimmuneDim" }, { "You", "VimmuneYou" }, { "  " .. item.title } }, { key = item.key, item = item })
    if open then
      gutter_lines(L, item, item.text, width, "VimmuneDim", 400)
    end
  elseif item.kind == "reasoning" then
    local running = item.status == "running"
    -- some models think without sharing a summary: nothing to unfold
    local empty = not running and #item.text == 0
    local chunks = {
      { " " .. (empty and "  " or arrow), "VimmuneDim" },
      running and { spin() .. " ", "VimmuneInfo" } or { "" },
      { item.title or (running and "Thinking" or "Thought"), "VimmuneThinking" },
      { " · " .. elapsed, "VimmuneDim" },
    }
    if not open and not running and #item.text > 0 then
      local first = vim.trim(item.text):match("^[^\n]*") or ""
      first = first:gsub("%*%*", "")
      chunks[#chunks + 1] = { "  " .. first:sub(1, math.max(0, width - 30)), "VimmuneDim" }
    end
    L:add(chunks, { key = item.key, item = item })
    if open and #item.text > 0 then
      -- thinking is plain text here; drop the bold markers of its headings
      local text = item.text:gsub("%*%*", "")
      gutter_lines(L, item, text, width, "VimmuneThinking", running and 30 or nil)
    end
  elseif item.kind == "tool" then
    local icon, hl
    if item.status == "running" then
      icon, hl = spin(), "VimmuneInfo"
    elseif item.status == "failed" then
      icon, hl = "✗", "VimmuneError"
    else
      icon, hl = "●", "VimmuneOk"
    end
    local l = L:add({
      { " " .. arrow, "VimmuneDim" },
      { icon .. " ", hl },
      { item.title or "Tool", "VimmuneTool" },
      { "  " .. (relpath(thread, item.detail) or ""), "VimmuneDetail" },
    }, { key = item.key, item = item })
    L:align_right(l, { { elapsed, "VimmuneDim" }, { " ", nil } })
    if open then
      local out = item.output or ""
      if out == "" then
        L:add({ { "    │ ", "VimmuneGutter" }, { "(no output)", "VimmuneDim" } }, { key = item.key, item = item })
      else
        local lines = vim.split(out, "\n", { plain = true })
        for i, line in ipairs(lines) do
          if i > 40 then
            L:add({ { "    ┊ … " .. (#lines - 40) .. " more lines", "VimmuneDim" } }, { key = item.key, item = item })
            break
          end
          L:add({ { "    │ ", "VimmuneGutter" }, { line:sub(1, 240), "VimmuneDim" } }, { key = item.key, item = item })
        end
      end
    end
  elseif item.kind == "message" then
    local text = require("vimmune.prompt").strip(item.text)
    if vim.trim(text) == "" then
      return
    end
    L:blank()
    L:markdown(text, "  ", { key = item.key, item = item }, item)
    L:blank()
  elseif item.kind == "notice" then
    local icons = { ok = { "✓", "VimmuneOk" }, warn = { "!", "VimmuneWarn" }, error = { "✗", "VimmuneError" }, info = { "•", "VimmuneInfo" } }
    local icon = icons[item.level] or icons.info
    local lines = D.wrap(item.text, width - 6)
    for i, line in ipairs(lines) do
      L:add({ { i == 1 and ("  " .. icon[1] .. " ") or "    ", icon[2] }, { line, icon[2] } }, { key = item.key, item = item })
    end
  end
end

-- Where the audit stands, in one line
local function state_chunks(thread)
  local icons = cfg().ui.icons
  local v = thread.verdict
  if thread:active() then
    local queued = thread.status == "queued"
    local text = queued and "Waiting for its turn" or thread.phase or "Answering"
    local chunks = { { " " .. (queued and icons.wait or spin()) .. " ", queued and "VimmuneDim" or "VimmuneInfo" }, { text } }
    if not queued then
      chunks[#chunks + 1] = { " · " .. D.duration(vim.uv.now() - (thread.turn_started or thread.started)), "VimmuneDim" }
    end
    return chunks
  elseif v then
    local ok = v.verdict == "approve"
    local words = ok and "Passed" or (thread.kind == "update" and "Blocked" or "Malicious")
    return {
      { " " .. (ok and icons.ok or icons.alert) .. " " .. words, ok and "VimmuneOk" or "VimmuneError" },
      { v.risk == "none" and "" or (" · %s%s"):format(v.risk, ok and " risk" or ""), D.RISK_HL[v.risk] or "VimmuneDim" },
    }
  elseif thread.status ~= "failed" then
    return { { " ■ No verdict", "VimmuneWarn" } }
  end
  return { { " ✗ Failed, no verdict", "VimmuneError" } }
end

local function header(L, thread)
  local l = L:add({
    { " " .. thread.name, "VimmuneTitle" },
    { thread.kind == "update" and "  update audit" or "  whole package audit", "VimmuneDim" },
  })
  local options = thread.options or require("vimmune.provider").options(thread.provider)
  L:align_right(l, ui().model_chunks(options, thread.provider, thread.model))

  local state = state_chunks(thread)
  local usage = {}
  if thread.usage.context then
    usage[#usage + 1] = D.tokens(thread.usage.context) .. " in"
  end
  if (thread.usage.output or 0) > 0 then
    usage[#usage + 1] = D.tokens(thread.usage.output) .. " out"
  end
  if thread.cost and thread.cost >= 0.005 then
    usage[#usage + 1] = ("$%.2f"):format(thread.cost)
  end
  if not thread:active() then
    usage[#usage + 1] = D.when(thread.time)
  end
  L:align_right(L:add(state), { { table.concat(usage, " · ") .. " ", "VimmuneDim" } })

  -- the subject: which commits, and what the pattern scan saw
  local u, meta = thread.update, { key = "subject" }
  local chunks = { { S.open and " ▾ " or " ▸ ", "VimmuneDim" } }
  if u then
    vim.list_extend(chunks, {
      { D.short(u.from), "VimmuneCommit" },
      { " → ", "VimmuneDim" },
      { D.short(u.to), "VimmuneCommit" },
    })
    if u.commits then
      chunks[#chunks + 1] = { "  " .. D.plural(#u.commits, "commit"), "VimmuneDim" }
    end
    if u.adds then
      chunks[#chunks + 1] = { "  +" .. u.adds, "VimmuneAdd" }
      chunks[#chunks + 1] = { " −" .. u.dels, "VimmuneDel" }
    end
  else
    chunks[#chunks + 1] = { D.short(thread.commit), "VimmuneCommit" }
    chunks[#chunks + 1] = { "  installed version", "VimmuneDim" }
  end
  if thread.signals and #thread.signals > 0 then
    chunks[#chunks + 1] = { "  ⚑ " .. D.plural(#thread.signals, "red flag"), "VimmuneWarn" }
  end
  L:add(chunks, meta)
  if S.open then
    D.commits(L, u and u.commits, 5, meta)
    D.signals(L, thread.signals, 5, meta)
    if not (u and u.commits) and #(thread.signals or {}) == 0 then
      L:add({ { "     nothing else to show", "VimmuneDim" } }, meta)
    end
  end
end

---@param width integer
---@param spinner string
function M.build(width, spinner)
  local thread = S.thread --[[@as vimmune.Thread]]
  S.spin = spinner
  local L = D.Lines.new(width)
  header(L, thread)
  local v = thread.verdict
  if v and not thread:active() then
    L:blank()
    L:add({ { " Verdict", "VimmuneSection" } }, { key = "verdict" })
    D.verdict(L, v, 3, { key = "verdict" })
  end
  if #thread.items > 0 then
    L:blank()
    L:add({ { " Thread", "VimmuneSection" } })
    for _, item in ipairs(thread.items) do
      item_lines(L, thread, item, width)
    end
  end
  L:blank()
  return L
end

function M.footer()
  local thread = S.thread --[[@as vimmune.Thread]]
  local keys = {}
  if thread:active() then
    keys[#keys + 1] = { "<C-c>", "stop" }
  else
    keys[#keys + 1] = { "i", "ask" }
    keys[#keys + 1] = { "r", "audit again" }
    local u = thread.kind == "update" and require("vimmune.lazy").updates[thread.name]
    local stands = u and require("vimmune.status").update(u)
    if stands and stands.go then
      keys[#keys + 1] = { "u", "update" }
    elseif stands and stands.state == "blocked" then
      keys[#keys + 1] = { "R", "release" }
      keys[#keys + 1] = { "s", "audit the installed version" }
    end
    local state = require("vimmune.status").package(thread.name).state
    if state == "malicious" or state == "blocked" then
      keys[#keys + 1] = { "X", state == "blocked" and "go back" or "quarantine" }
    end
  end
  keys[#keys + 1] = { "<Tab>", "fold" }
  return keys
end

function M.busy()
  return S.thread ~= nil and S.thread:active() and S.thread.status ~= "queued"
end

local function toggle()
  local row = ui().row()
  local item = row.item
  if item and item.kind ~= "message" and item.kind ~= "notice" then
    item.open = not is_open(item)
  elseif row.key == "subject" then
    S.open = not S.open
  else
    return
  end
  ui().render()
  -- keep the cursor on the header that was toggled
  local line = ui().find(row.key)
  if line then
    api.nvim_win_set_cursor(0, { line, 0 })
  end
end

local function fold_all(open)
  for _, item in ipairs(S.thread.items) do
    if item.kind ~= "message" and item.kind ~= "notice" then
      item.open = open
    end
  end
  S.open = open
  ui().render()
end

local function jump(dir)
  local rows = M.rows or {}
  local lnum = api.nvim_win_get_cursor(0)[1]
  local here = rows[lnum] and rows[lnum].key
  local l = lnum + dir
  while l >= 1 and l <= api.nvim_buf_line_count(0) do
    local key = rows[l] and rows[l].key
    if key and key ~= here then
      return api.nvim_win_set_cursor(0, { ui().find(key), 0 })
    end
    l = l + dir
  end
end

local function again(kind)
  local thread = S.thread --[[@as vimmune.Thread]]
  local started = review().start({ thread.name }, kind)[1]
  if not started then
    return vim.notify(
      kind == "update" and "vimmune: this update is not pending anymore" or "vimmune: not an installed git plugin",
      vim.log.levels.INFO
    )
  end
  ui().thread(started)
end

local HELP = {
  { "i", "ask the reviewer a follow-up question" },
  { "r", "audit again, with the model picked now" },
  { "u", "install this update" },
  { "s", "audit the installed version" },
  { "R", "release a blocked update" },
  { "d", "open the diff" },
  { "X", "uninstall a malicious package, or undo a blocked update" },
  { "<C-c>", "stop this audit" },
  { "<Tab> <CR>", "fold or unfold the block under the cursor" },
  { "zM zR", "fold or unfold everything" },
  { "]] [[", "next or previous block" },
  { "m", "pick the model for the next audits" },
  { "q <Esc> <BS>", "back to the hub; the audit keeps running" },
}

local function keymaps()
  local back = {
    function()
      ui().hub({ focus = S.thread.name })
    end,
    "Back to the hub",
  }
  local fold = { toggle, "Fold" }
  return {
    q = back,
    ["<Esc>"] = back,
    ["<BS>"] = back,
    ["<Tab>"] = fold,
    ["<CR>"] = fold,
    za = fold,
    zM = {
      function()
        fold_all(false)
      end,
      "Fold all",
    },
    zR = {
      function()
        fold_all(true)
      end,
      "Unfold all",
    },
    ["]]"] = {
      function()
        jump(1)
      end,
      "Next block",
    },
    ["[["] = {
      function()
        jump(-1)
      end,
      "Previous block",
    },
    ["<C-c>"] = {
      function()
        review().stop(S.thread)
      end,
      "Stop",
    },
    i = {
      function()
        local thread = S.thread
        vim.ui.input({ prompt = "Ask about " .. thread.name .. ": " }, function(text)
          if text and vim.trim(text) ~= "" then
            review().ask(thread, text)
          end
        end)
      end,
      "Ask the reviewer",
    },
    r = {
      function()
        again(S.thread.kind)
      end,
      "Audit again",
    },
    s = {
      function()
        again("package")
      end,
      "Audit the installed version",
    },
    u = {
      function()
        require("vimmune.guard").request("update", { S.thread.name })
      end,
      "Update",
    },
    R = {
      function()
        require("vimmune.ui.hub").release(S.thread.name)
      end,
      "Release",
    },
    X = {
      function()
        require("vimmune.ui.hub").quarantine(S.thread.name)
      end,
      "Quarantine",
    },
    d = {
      function()
        local u = S.thread.update
        ui().diff(S.thread.name, u and u.from, u and u.to)
      end,
      "Diff",
    },
    m = {
      function()
        require("vimmune.ui.picker").open()
      end,
      "Pick the model",
    },
    ["?"] = {
      function()
        ui().help(HELP)
      end,
      "Keys",
    },
  }
end

function M.buf()
  if not (S.buf and api.nvim_buf_is_loaded(S.buf)) then
    S.buf = D.buffer("vimmune", keymaps())
  end
  return S.buf
end

---@param thread vimmune.Thread
function M.enter(thread)
  if S.thread ~= thread then
    S.thread, S.open, M.rows = thread, false, nil
  end
  if not S.hooked[thread] then
    S.hooked[thread] = true
    thread:on_change(function(t)
      if t == S.thread then
        ui().schedule()
      end
    end)
  end
end

return M
