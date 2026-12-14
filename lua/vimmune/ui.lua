-- The thread view: a float above :Lazy that draws a vimmune.Thread live.
--
-- Layout, top to bottom: header (provider, model, status, tokens), the
-- updates under review, the thread itself (your request, thinking, tool
-- calls, the reviewer's replies, notices) and the verdicts. Requests,
-- thinking, tool calls and update rows fold open and closed with <Tab>.
--
-- The whole buffer is redrawn from the thread on every change (throttled).
-- Markdown in replies is highlighted by Neovim's markdown parser; everything
-- else is drawn with extmarks on top of it.
local M = {}

local api = vim.api
local ns = api.nvim_create_namespace("vimmune")
local SPIN = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

local S = {
  buf = nil, ---@type integer?
  win = nil, ---@type integer?
  thread = nil, ---@type vimmune.Thread?
  rows = {}, ---@type table<integer, {item?: vimmune.Item, plugin?: string}>
  open = {}, ---@type table<string, boolean> update rows folded open
  hooked = setmetatable({}, { __mode = "k" }),
  frame = 1,
  pending = false,
  footer = nil,
}

local function cfg()
  return require("vimmune.config").options
end

function M.colors()
  local links = {
    VimmuneBrand = "Special",
    VimmuneTitle = "Title",
    VimmuneSection = "Title",
    VimmuneDim = "Comment",
    VimmuneOk = "DiagnosticOk",
    VimmuneError = "DiagnosticError",
    VimmuneWarn = "DiagnosticWarn",
    VimmuneInfo = "DiagnosticInfo",
    VimmuneThinking = "Comment",
    VimmuneGutter = "WinSeparator",
    VimmuneTool = "Function",
    VimmuneDetail = "Directory",
    VimmuneYou = "Statement",
    VimmuneKey = "Special",
    VimmuneCommit = "Constant",
    VimmuneAdd = "Added",
    VimmuneDel = "Removed",
  }
  for group, link in pairs(links) do
    api.nvim_set_hl(0, group, { link = link, default = true })
  end
end

-- Line builder: each line is a list of {text, hl} chunks
local Lines = {}
Lines.__index = Lines

function Lines.new(width)
  return setmetatable({ lines = {}, hls = {}, marks = {}, right = {}, rows = {}, width = width }, Lines)
end

---@param chunks {[1]: string, [2]?: string}[]
---@param meta? table
function Lines:add(chunks, meta)
  local parts, col = {}, 0
  local lnum = #self.lines
  for _, c in ipairs(chunks) do
    local text = (c[1] or ""):gsub("[\r\n]", " ")
    if c[2] and #text > 0 then
      self.hls[#self.hls + 1] = { lnum, col, col + #text, c[2] }
    end
    parts[#parts + 1] = text
    col = col + #text
  end
  self.lines[#self.lines + 1] = table.concat(parts)
  if meta then
    self.rows[lnum + 1] = meta
  end
  return lnum
end

function Lines:blank()
  if #self.lines > 0 and self.lines[#self.lines] ~= "" then
    self:add({})
  end
end

function Lines:align_right(lnum, chunks)
  self.right[#self.right + 1] = { lnum, chunks }
end

-- Markdown highlights for one piece of the reviewer's prose. Each message is
-- parsed on its own, so nothing else in the view (file contents, evidence,
-- diffs) is ever read as markdown and has characters concealed.
local function markdown_marks(text)
  local ok, parser = pcall(vim.treesitter.get_string_parser, text, "markdown")
  if not ok then
    return {}
  end
  parser:parse(true)
  local marks = {}
  parser:for_each_tree(function(tree, ltree)
    local lang = ltree:lang()
    local query = vim.treesitter.query.get(lang, "highlights")
    if not query then
      return
    end
    for id, node, metadata in query:iter_captures(tree:root(), text) do
      local name = query.captures[id]
      if name:sub(1, 1) ~= "_" and name ~= "spell" and name ~= "nospell" then
        local sr, sc, er, ec = node:range()
        marks[#marks + 1] = {
          sr,
          sc,
          er,
          ec,
          hl = name ~= "conceal" and ("@" .. name .. "." .. lang) or nil,
          conceal = metadata.conceal or (metadata[id] and metadata[id].conceal),
        }
      end
    end
  end)
  return marks
end

---@param text string markdown written by the reviewer
---@param cache table remembers the parse between renders while text streams
function Lines:markdown(text, indent, meta, cache)
  if cache.md_text ~= text then
    cache.md_text, cache.md_marks = text, markdown_marks(text)
  end
  local first = #self.lines
  local lines = vim.split(text, "\n", { plain = true })
  for _, line in ipairs(lines) do
    self:add({ { indent .. line } }, meta)
  end
  local last = #self.lines - 1
  for _, m in ipairs(cache.md_marks) do
    local sr, sc, er, ec = first + m[1], #indent + m[2], first + m[3], #indent + m[4]
    if er > last then
      er, ec = last, #self.lines[last + 1]
    elseif m[4] == 0 then
      ec = 0
    end
    if sr <= last then
      self.marks[#self.marks + 1] = {
        sr,
        sc,
        { end_row = er, end_col = ec, hl_group = m.hl, conceal = m.conceal, priority = 150, strict = false },
      }
    end
  end
end

local function wrap(text, width)
  width = math.max(width, 20)
  local out = {}
  for _, para in ipairs(vim.split(text, "\n", { plain = true })) do
    local indent = para:match("^%s*")
    local line = ""
    for word in para:gmatch("%S+") do
      if line == "" then
        line = indent .. word
      elseif api.nvim_strwidth(line) + 1 + api.nvim_strwidth(word) > width then
        out[#out + 1] = line
        line = indent .. word
      else
        line = line .. " " .. word
      end
      while api.nvim_strwidth(line) > width + 20 do
        out[#out + 1] = line:sub(1, width)
        line = line:sub(width + 1)
      end
    end
    out[#out + 1] = line
  end
  while #out > 0 and out[#out] == "" do
    out[#out] = nil
  end
  return out
end

local function short(hash)
  return hash and hash:sub(1, 7) or "???????"
end

-- cut the last chunk so the row stays on one screen line
local function fit(chunks, width)
  local room = width - 1
  for i = 1, #chunks - 1 do
    room = room - api.nvim_strwidth(chunks[i][1])
  end
  local last = chunks[#chunks]
  if api.nvim_strwidth(last[1]) > room then
    local text = vim.fn.strcharpart(last[1], 0, math.max(room, 0))
    while #text > 0 and api.nvim_strwidth(text) > room - 1 do
      text = vim.fn.strcharpart(text, 0, vim.fn.strchars(text) - 1)
    end
    last[1] = room > 1 and (text .. "…") or ""
  end
  return chunks
end

local function tokens(n)
  if not n then
    return nil
  end
  return n >= 1000 and ("%.1fk"):format(n / 1000) or tostring(n)
end

local function duration(ms)
  local s = math.floor(ms / 1000)
  if s < 60 then
    return s .. "s"
  end
  return ("%d:%02d"):format(math.floor(s / 60), s % 60)
end

local function spinner()
  return SPIN[S.frame]
end

local function plural(n, word)
  return ("%d %s%s"):format(n, word, n == 1 and "" or "s")
end

local RISK_HL = { none = "VimmuneOk", low = "VimmuneInfo", medium = "VimmuneWarn", high = "VimmuneError", critical = "VimmuneError" }

-- icon, highlight and label of an update row
local function row_state(thread, name)
  local state = thread.state[name]
  local v = thread.verdicts[name]
  local risk = v and v.risk or "?"
  local map = {
    preparing = { spinner(), "VimmuneInfo", "preparing" },
    reviewing = { spinner(), "VimmuneInfo", "reviewing" },
    approved = { "✓", "VimmuneOk", "approved · " .. risk },
    installing = { spinner(), "VimmuneInfo", "installing" },
    installed = { "✓", "VimmuneOk", "installed" },
    failed = { "!", "VimmuneError", "update failed" },
    blocked = { "✗", "VimmuneError", "blocked · " .. risk .. " · pinned" },
    unreviewed = { "?", "VimmuneWarn", "no verdict" },
    scanning = { spinner(), "VimmuneInfo", "deep scan" },
    clean = { "✓", "VimmuneWarn", "installed copy clean · update pinned" },
    quarantined = { "✗", "VimmuneError", "quarantined" },
    uninstalled = { "✗", "VimmuneError", "uninstalled" },
    unscanned = { "?", "VimmuneWarn", "scan incomplete" },
  }
  return unpack(map[state] or { "·", "VimmuneDim", state or "" })
end

local function relpath(thread, path)
  if type(path) ~= "string" then
    return path
  end
  if thread.ws and path:sub(1, #thread.ws + 1) == thread.ws .. "/" then
    path = path:sub(#thread.ws + 2)
  end
  return (path:gsub("^" .. vim.pesc(vim.env.HOME or "~"), "~"))
end

local function header(L, thread)
  local kind = thread.kind == "audit" and "security audit" or "deep scan"
  local l = L:add({ { " 󰕥 ", "VimmuneBrand" }, { "vimmune", "VimmuneTitle" }, { "  " .. kind, "VimmuneDim" } })
  local p = require("vimmune.provider").get(thread.provider)
  local popts = thread.options or require("vimmune.provider").options(thread.provider)
  local right = { { p and p.label or thread.provider, "VimmuneKey" } }
  right[#right + 1] = { " · " .. (thread.model or popts.model or "default model"), "VimmuneDim" }
  if popts.effort then
    right[#right + 1] = { " · " .. popts.effort, "VimmuneDim" }
  end
  right[#right + 1] = { " ", nil }
  L:align_right(l, right)

  local status
  if thread.status == "preparing" or thread.status == "running" then
    status = { { " " .. spinner() .. " ", "VimmuneInfo" }, { thread.phase or (thread.turn and "Working" or "Working") } }
    status[#status + 1] = { " · " .. duration(vim.uv.now() - (thread.turn_started or thread.started)), "VimmuneDim" }
  elseif thread.status == "stopped" then
    status = { { " ■ ", "VimmuneWarn" }, { "Stopped" } }
  elseif thread.status == "failed" then
    status = { { " ✗ ", "VimmuneError" }, { "Failed" } }
  else
    local counts = {}
    for _, s in pairs(thread.state) do
      counts[s] = (counts[s] or 0) + 1
    end
    local parts = {}
    for _, k in ipairs({ "installed", "approved", "blocked", "quarantined", "uninstalled", "clean", "unreviewed", "failed" }) do
      if counts[k] then
        parts[#parts + 1] = counts[k] .. " " .. k
      end
    end
    status = { { " ● ", "VimmuneOk" }, { #parts > 0 and table.concat(parts, " · ") or "Done" } }
    if thread.session then
      status[#status + 1] = { " · press i to ask the reviewer", "VimmuneDim" }
    end
  end
  if thread.usage.context then
    status[#status + 1] = { " · ctx " .. tokens(thread.usage.context), "VimmuneDim" }
  end
  if thread.usage.output and thread.usage.output > 0 then
    status[#status + 1] = { " · out " .. tokens(thread.usage.output), "VimmuneDim" }
  end
  if thread.cost then
    status[#status + 1] = { (" · $%.2f"):format(thread.cost), "VimmuneDim" }
  end
  L:add(status)
end

local function update_rows(L, thread)
  local names = {}
  for _, u in ipairs(thread.updates) do
    names[#names + 1] = u.name
  end
  -- deep scans outside an audit get rows too
  for name in pairs(thread.state) do
    if not thread:update(name) then
      names[#names + 1] = name
    end
  end
  if #names == 0 then
    return
  end
  L:blank()
  L:add({ { " " .. (thread.kind == "audit" and "Updates" or "Package"), "VimmuneSection" } })
  local width = 0
  for _, n in ipairs(names) do
    width = math.max(width, api.nvim_strwidth(n))
  end
  local heuristics = require("vimmune.heuristics")
  for _, name in ipairs(names) do
    local u = thread:update(name)
    local icon, hl, label = row_state(thread, name)
    local chunks = {
      { "  " .. (S.open[name] and "▾ " or "▸ "), "VimmuneDim" },
      { icon, hl },
      { " " .. name .. string.rep(" ", width - api.nvim_strwidth(name)) },
    }
    if u then
      vim.list_extend(chunks, {
        { "  " .. short(u.from), "VimmuneCommit" },
        { " → ", "VimmuneDim" },
        { short(u.to), "VimmuneCommit" },
      })
      if u.commits then
        chunks[#chunks + 1] = { "  " .. plural(#u.commits, "commit"), "VimmuneDim" }
      end
      if u.adds then
        chunks[#chunks + 1] = { "  +" .. u.adds, "VimmuneAdd" }
        chunks[#chunks + 1] = { " −" .. u.dels, "VimmuneDel" }
      end
    end
    local signals = u and u.signals or (thread.inventory and thread.inventory[name] and thread.inventory[name].signals)
    local _, order = heuristics.summary(signals)
    if #order > 0 then
      -- the flags get whatever room the right-aligned state label leaves
      local used = 0
      for _, c in ipairs(chunks) do
        used = used + api.nvim_strwidth(c[1])
      end
      local room = L.width - used - api.nvim_strwidth(label) - 3
      local flags = "  ⚑"
      for i, rule in ipairs(order) do
        local more = i < #order and (" +" .. (#order - i)) or ""
        if api.nvim_strwidth(flags .. " " .. rule .. more) > room then
          flags = flags .. " +" .. (#order - i + 1)
          break
        end
        flags = flags .. " " .. rule
      end
      if api.nvim_strwidth(flags) <= room then
        chunks[#chunks + 1] = { flags, "VimmuneWarn" }
      end
    end
    local l = L:add(chunks, { plugin = name })
    L:align_right(l, { { label, hl }, { " ", nil } })

    if S.open[name] then
      for i, c in ipairs(u and u.commits or {}) do
        if i > 12 then
          L:add({ { ("      … %d more commits"):format(#u.commits - 12), "VimmuneDim" } }, { plugin = name })
          break
        end
        L:add(
          fit({
            { "      " .. c.short, "VimmuneCommit" },
            { " " .. c.date .. " " .. c.author, "VimmuneDim" },
            { "  " .. c.subject },
          }, L.width),
          { plugin = name }
        )
      end
      for i, s in ipairs(signals or {}) do
        if i > 20 then
          L:add({ { ("      … %d more signals"):format(#signals - 20), "VimmuneDim" } }, { plugin = name })
          break
        end
        L:add(
          fit({
            { "      ⚑ ", "VimmuneWarn" },
            { s.severity, RISK_HL[s.severity] or "VimmuneWarn" },
            { "  " .. s.label, "VimmuneWarn" },
            { "  " .. s.file .. (s.line and (":" .. s.line) or ""), "VimmuneDetail" },
            { s.text and ("  " .. vim.trim(s.text)) or "", "VimmuneDim" },
          }, L.width),
          { plugin = name }
        )
      end
      if u and (u.signals == nil or #u.signals == 0) and not u.commits then
        L:add({ { "      nothing collected yet", "VimmuneDim" } }, { plugin = name })
      end
    end
  end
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
  local lines = wrap(text, width - 6)
  local first = 1
  if limit and #lines > limit then
    first = #lines - limit + 1
    L:add({ { "    ┊ … " .. (first - 1) .. " earlier lines", "VimmuneDim" } }, { item = item })
  end
  for i = first, #lines do
    L:add({ { "    │ ", "VimmuneGutter" }, { lines[i], hl } }, { item = item })
  end
end

local function item_lines(L, thread, item, width)
  local open = is_open(item)
  local arrow = open and "▾ " or "▸ "
  local elapsed = item.ended and duration(item.ended - item.started) or duration(vim.uv.now() - item.started)

  if item.kind == "request" then
    L:blank()
    L:add({ { " " .. arrow, "VimmuneDim" }, { "You", "VimmuneYou" }, { "  " .. item.title } }, { item = item })
    if open then
      gutter_lines(L, item, item.text, width, "VimmuneDim", 400)
    end
  elseif item.kind == "reasoning" then
    local running = item.status == "running"
    -- some models think without sharing a summary: nothing to unfold
    local empty = not running and #item.text == 0
    local chunks = {
      { " " .. (empty and "  " or arrow), "VimmuneDim" },
      running and { spinner() .. " ", "VimmuneInfo" } or { "" },
      { item.title or (running and "Thinking" or "Thought"), "VimmuneThinking" },
      { " · " .. elapsed, "VimmuneDim" },
    }
    if not open and not running and #item.text > 0 then
      local first = vim.trim(item.text):match("^[^\n]*") or ""
      first = first:gsub("%*%*", "")
      chunks[#chunks + 1] = { "  " .. first:sub(1, math.max(0, width - 30)), "VimmuneDim" }
    end
    L:add(chunks, { item = item })
    if open and #item.text > 0 then
      -- thinking is plain text here; drop the bold markers of its headings
      local text = item.text:gsub("%*%*", "")
      gutter_lines(L, item, text, width, "VimmuneThinking", running and 30 or nil)
    end
  elseif item.kind == "tool" then
    local icon, hl
    if item.status == "running" then
      icon, hl = spinner(), "VimmuneInfo"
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
    }, { item = item })
    L:align_right(l, { { elapsed, "VimmuneDim" }, { " ", nil } })
    if open then
      local out = item.output or ""
      if out == "" then
        L:add({ { "    │ ", "VimmuneGutter" }, { "(no output)", "VimmuneDim" } }, { item = item })
      else
        local lines = vim.split(out, "\n", { plain = true })
        for i, line in ipairs(lines) do
          if i > 40 then
            L:add({ { "    ┊ … " .. (#lines - 40) .. " more lines", "VimmuneDim" } }, { item = item })
            break
          end
          L:add({ { "    │ ", "VimmuneGutter" }, { line:sub(1, 240), "VimmuneDim" } }, { item = item })
        end
      end
    end
  elseif item.kind == "message" then
    local text = require("vimmune.prompt").strip(item.text)
    if vim.trim(text) == "" then
      return
    end
    L:blank()
    L:markdown(text, "  ", { item = item }, item)
    L:blank()
  elseif item.kind == "notice" then
    local icons = { ok = { "✓", "VimmuneOk" }, warn = { "!", "VimmuneWarn" }, error = { "✗", "VimmuneError" }, info = { "•", "VimmuneInfo" } }
    local icon = icons[item.level] or icons.info
    local lines = wrap(item.text, width - 6)
    for i, line in ipairs(lines) do
      L:add({ { i == 1 and ("  " .. icon[1] .. " ") or "    ", icon[2] }, { line, icon[2] } }, { item = item })
    end
  end
end

local function verdict_lines(L, thread, width)
  local function section(title, list, map)
    if #list == 0 then
      return
    end
    L:blank()
    L:add({ { " " .. title, "VimmuneSection" } })
    for _, name in ipairs(list) do
      local v = map[name]
      local ok = v.verdict == "approve"
      L:add({
        { "  " .. (ok and "✓ " or "✗ "), ok and "VimmuneOk" or "VimmuneError" },
        { name, "VimmuneTitle" },
        { "  " .. v.risk, RISK_HL[v.risk] or "VimmuneDim" },
      }, { plugin = name })
      for _, line in ipairs(wrap(v.summary, width - 8)) do
        L:add({ { "    " .. line } }, { plugin = name })
      end
      for _, f in ipairs(v.findings) do
        if type(f) == "table" then
          local where = tostring(f.file or "?") .. (f.line and (":" .. tostring(f.line)) or "")
          L:add({
            { "      ⚑ ", RISK_HL[f.severity] or "VimmuneWarn" },
            { tostring(f.severity or "?"), RISK_HL[f.severity] or "VimmuneWarn" },
            { "  " .. tostring(f.category or ""), "VimmuneWarn" },
            { "  " .. where, "VimmuneDetail" },
          }, { plugin = name })
          for _, line in ipairs(wrap(tostring(f.detail or ""), width - 12)) do
            L:add({ { "        " .. line, "VimmuneDim" } }, { plugin = name })
          end
        end
      end
    end
  end
  local audited, scanned = {}, {}
  for _, u in ipairs(thread.updates) do
    if thread.verdicts[u.name] then
      audited[#audited + 1] = u.name
    end
  end
  for name in pairs(thread.scans) do
    scanned[#scanned + 1] = name
  end
  table.sort(scanned)
  section("Verdict", audited, thread.verdicts)
  section("Deep scan", scanned, thread.scans)
end

local function build(thread, width)
  local L = Lines.new(width)
  header(L, thread)
  update_rows(L, thread)
  if #thread.items > 0 then
    L:blank()
    L:add({ { " Thread", "VimmuneSection" } })
    for _, item in ipairs(thread.items) do
      item_lines(L, thread, item, width)
    end
  end
  verdict_lines(L, thread, width)
  L:blank()
  return L
end

local function footer(thread)
  local keys = { { "<Tab>", "fold" } }
  if thread:active() then
    keys[#keys + 1] = { "<C-c>", "stop" }
  else
    if thread.session then
      keys[#keys + 1] = { "i", "ask" }
    end
    for _, s in pairs(thread.state) do
      if s == "blocked" then
        keys[#keys + 1] = { "s", "deep scan" }
        break
      end
    end
    for _, s in pairs(thread.state) do
      if s == "approved" then
        keys[#keys + 1] = { "a", "install approved" }
        break
      end
    end
    keys[#keys + 1] = { "r", "re-run" }
  end
  keys[#keys + 1] = { "m", "model" }
  if #thread.updates > 0 then
    keys[#keys + 1] = { "d", "diff" }
  end
  keys[#keys + 1] = { "q", "close" }
  keys[#keys + 1] = { "?", "help" }
  local ret = { { " ", "FloatBorder" } }
  for i, k in ipairs(keys) do
    ret[#ret + 1] = { k[1], "VimmuneKey" }
    ret[#ret + 1] = { " " .. k[2] .. (i < #keys and "   " or " "), "FloatFooter" }
  end
  return ret
end

function M.visible()
  return S.win ~= nil and api.nvim_win_is_valid(S.win)
end

function M.render()
  if not M.visible() or not S.thread then
    return
  end
  local thread = S.thread
  local width = api.nvim_win_get_width(S.win)
  local L = build(thread, width)

  local count = api.nvim_buf_line_count(S.buf)
  local cursor = api.nvim_win_get_cursor(S.win)
  local follow = cursor[1] >= count - 1

  vim.bo[S.buf].modifiable = true
  api.nvim_buf_set_lines(S.buf, 0, -1, false, L.lines)
  vim.bo[S.buf].modifiable = false
  api.nvim_buf_clear_namespace(S.buf, ns, 0, -1)
  for _, h in ipairs(L.hls) do
    api.nvim_buf_set_extmark(S.buf, ns, h[1], h[2], { end_col = h[3], hl_group = h[4], priority = 200 })
  end
  for _, m in ipairs(L.marks) do
    api.nvim_buf_set_extmark(S.buf, ns, m[1], m[2], m[3])
  end
  for _, r in ipairs(L.right) do
    api.nvim_buf_set_extmark(S.buf, ns, r[1], 0, { virt_text = r[2], virt_text_pos = "right_align", priority = 200 })
  end
  S.rows = L.rows

  local new_count = #L.lines
  if follow then
    api.nvim_win_set_cursor(S.win, { new_count, 0 })
  elseif cursor[1] > new_count then
    api.nvim_win_set_cursor(S.win, { new_count, 0 })
  end

  if cfg().ui.border ~= "none" then
    local f = footer(thread)
    local key = vim.inspect(f)
    if key ~= S.footer then
      S.footer = key
      api.nvim_win_set_config(S.win, { footer = f, footer_pos = "center" })
    end
  end
end

function M.schedule()
  if S.pending then
    return
  end
  S.pending = true
  vim.defer_fn(function()
    S.pending = false
    M.render()
  end, 40)
end

local function win_config()
  local o = cfg().ui
  local function size(max, v)
    return v > 1 and math.min(v, max) or math.floor(max * v)
  end
  local width = size(vim.o.columns, o.size.width)
  local height = size(vim.o.lines - 3, o.size.height)
  local conf = {
    relative = "editor",
    width = width,
    height = height,
    row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.floor((vim.o.columns - width) / 2),
    style = "minimal",
    border = o.border,
    zindex = 60, -- above :Lazy (50)
  }
  if o.border ~= "none" then
    conf.title = { { " vimmune ", "FloatTitle" } }
    conf.title_pos = "center"
  end
  return conf
end

-- Item or update row under the cursor
local function current()
  if not M.visible() then
    return {}
  end
  local lnum = api.nvim_win_get_cursor(S.win)[1]
  return S.rows[lnum] or {}
end

local function toggle()
  local row = current()
  if row.item then
    local item = row.item
    if item.kind == "message" or item.kind == "notice" then
      return
    end
    item.open = not is_open(item)
    M.render()
    -- keep the cursor on the header that was toggled
    for l, r in pairs(S.rows) do
      if r.item == item then
        api.nvim_win_set_cursor(S.win, { l, 0 })
        break
      end
    end
  elseif row.plugin then
    S.open[row.plugin] = not S.open[row.plugin]
    M.render()
  end
end

local function fold_all(open)
  for _, item in ipairs(S.thread and S.thread.items or {}) do
    if item.kind ~= "message" and item.kind ~= "notice" then
      item.open = open
    end
  end
  M.render()
end

local function jump(dir)
  local lnum = api.nvim_win_get_cursor(S.win)[1]
  local count = api.nvim_buf_line_count(S.buf)
  local here = S.rows[lnum] or {}
  local l = lnum + dir
  while l >= 1 and l <= count do
    local r = S.rows[l]
    if r and (r.item or r.plugin) and (r.item ~= here.item or r.plugin ~= here.plugin) then
      local prev = S.rows[l - 1]
      -- land on the first line of the block
      if not (prev and prev.item == r.item and prev.plugin == r.plugin and dir < 0) then
        api.nvim_win_set_cursor(S.win, { l, 0 })
        return
      end
    end
    l = l + dir
  end
end

local function pick_blocked(cb)
  local list = {}
  for name, s in pairs(S.thread and S.thread.state or {}) do
    if s == "blocked" then
      list[#list + 1] = name
    end
  end
  table.sort(list)
  if #list == 0 then
    return vim.notify("vimmune: put the cursor on a plugin to deep-scan it", vim.log.levels.INFO)
  end
  vim.ui.select(list, { prompt = "Deep-scan the installed version of:" }, function(name)
    if name then
      cb(name)
    end
  end)
end

local function scan()
  local row = current()
  local review = require("vimmune.review")
  if row.plugin then
    return review.scan(row.plugin)
  end
  pick_blocked(review.scan)
end

local function diff()
  local row = current()
  local u = row.plugin and S.thread and S.thread:update(row.plugin)
  if not u or not u.diff_path then
    return vim.notify("vimmune: put the cursor on an update to open its diff", vim.log.levels.INFO)
  end
  vim.cmd.tabnew(vim.fn.fnameescape(u.diff_path))
  vim.bo.readonly = true
  vim.bo.modifiable = false
  vim.bo.filetype = "diff"
end

local function ask()
  vim.ui.input({ prompt = "Ask the reviewer: " }, function(text)
    if text and vim.trim(text) ~= "" then
      require("vimmune.review").ask(text)
    end
  end)
end

local function pad(text, width)
  return text .. string.rep(" ", width - api.nvim_strwidth(text))
end

-- Model picker: every provider's models in one list, live from each CLI, then
-- the effort levels the chosen model accepts. The choice is saved and used by
-- the next review; on_done(provider?) runs after a pick or a cancel.
---@param on_done? fun(provider?: string)
function M.pick_model(on_done)
  on_done = on_done or function() end
  local provider = require("vimmune.provider")
  local config = require("vimmune.config")
  local loaded = false
  provider.catalog(function(catalog, errors)
    loaded = true
    local entries, label_w, name_w = {}, 0, 0
    for _, id in ipairs(provider.list()) do
      local o, label = provider.options(id), provider.get(id).label
      for _, m in ipairs(catalog[id] or {}) do
        entries[#entries + 1] = {
          provider = id,
          label = label,
          model = m,
          current = id == config.options.provider and (m.id == o.model or (o.model == nil and m.default)),
        }
        label_w = math.max(label_w, api.nvim_strwidth(label))
        name_w = math.max(name_w, api.nvim_strwidth(m.name))
      end
      if errors[id] then
        vim.notify(("vimmune: no %s models: %s"):format(label, errors[id]), vim.log.levels.WARN)
      end
    end
    if #entries == 0 then
      return on_done()
    end
    -- the current model comes first, so <CR> keeps it
    for i, e in ipairs(entries) do
      if e.current then
        table.insert(entries, 1, table.remove(entries, i))
        break
      end
    end
    vim.ui.select(entries, {
      prompt = "vimmune model",
      format_item = function(e)
        -- the mark goes first: narrow pickers cut the end of the line
        return ("%s%s  %s  %s"):format(
          e.current and "● " or "  ",
          pad(e.label, label_w),
          pad(e.model.name, name_w),
          e.model.description or ""
        )
      end,
    }, function(e)
      if not e then
        return on_done()
      end
      local function choose(effort)
        config.select(e.provider, e.model.id, effort)
        local what = e.label .. " · " .. e.model.name .. (effort and (" · " .. effort) or "")
        vim.notify("vimmune: reviews run on " .. what, vim.log.levels.INFO)
        on_done(e.provider)
      end
      local efforts = e.model.efforts
      if #efforts == 0 then
        return choose(nil)
      end
      local now = provider.options(e.provider).effort
      local suggested = vim.tbl_contains(efforts, now) and now
        or e.model.default_effort
        or (vim.tbl_contains(efforts, "high") and "high")
        or efforts[1]
      vim.ui.select(efforts, {
        prompt = "vimmune effort · " .. e.model.name,
        format_item = function(effort)
          if effort ~= suggested then
            return "  " .. effort
          end
          return "● " .. effort .. (effort == now and "  (current)" or "  (default)")
        end,
      }, function(effort)
        if effort then
          choose(effort)
        else
          on_done()
        end
      end)
    end)
  end)
  if not loaded then
    vim.notify("vimmune: loading models…", vim.log.levels.INFO)
  end
end

-- The picker opens in whatever window vim.ui.select provides, which can sit
-- below this float, so the float steps aside while you pick
local function choose_model()
  local thread = S.thread
  M.close()
  M.pick_model(function(id)
    local running = thread and thread:active()
    if id and running and thread.kind == "audit" then
      -- the review in progress switches to the new model
      return require("vimmune.review").audit({ provider = id })
    end
    if thread then
      M.open(thread)
    end
    if id and thread and not running then
      thread:notice("The next review runs on the new model. Press r to run this audit again with it.", "info")
    end
  end)
end

local HELP = {
  { "<Tab> za <CR>", "fold or unfold the block or plugin under the cursor" },
  { "zM / zR", "fold / unfold every block" },
  { "]] / [[", "next / previous block" },
  { "i", "ask the reviewer a follow-up question" },
  { "s", "deep-scan the installed version of the plugin under the cursor" },
  { "a", "install the approved updates (when auto_update is off)" },
  { "d", "open the diff of the update under the cursor" },
  { "r", "run the audit again" },
  { "m", "choose the provider, model and effort" },
  { "<C-c>", "stop the review" },
  { "q <Esc>", "close (the review keeps running; :Vimmune reopens it)" },
}

local function help()
  local lines = { "vimmune keys", "" }
  for _, h in ipairs(HELP) do
    lines[#lines + 1] = ("%-14s %s"):format(h[1], h[2])
  end
  vim.notify(table.concat(lines, "\n"), vim.log.levels.INFO, { title = "vimmune" })
end

local function keymaps(buf)
  local review = require("vimmune.review")
  local function map(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true, desc = desc })
  end
  map("q", M.close, "Close")
  map("<Esc>", M.close, "Close")
  map("<C-c>", review.stop, "Stop the review")
  map("<Tab>", toggle, "Fold")
  map("za", toggle, "Fold")
  map("<CR>", toggle, "Fold")
  map("zM", function()
    fold_all(false)
  end, "Fold all")
  map("zR", function()
    fold_all(true)
  end, "Unfold all")
  map("]]", function()
    jump(1)
  end, "Next block")
  map("[[", function()
    jump(-1)
  end, "Previous block")
  map("i", ask, "Ask the reviewer")
  map("s", scan, "Deep scan")
  map("a", function()
    review.apply()
  end, "Install approved updates")
  map("d", diff, "Open diff")
  map("r", function()
    review.audit({ provider = S.thread and S.thread.provider })
  end, "Re-run the audit")
  map("m", choose_model, "Choose the model")
  map("?", help, "Help")
end

local function ensure_buf()
  if S.buf and api.nvim_buf_is_valid(S.buf) then
    return S.buf
  end
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "vimmune"
  vim.bo[buf].modifiable = false
  keymaps(buf)
  S.buf = buf
  return buf
end

local timer
local function tick()
  if not M.visible() then
    if timer then
      timer:stop()
    end
    return
  end
  local thread = S.thread
  local busy = thread and thread:active()
  if not busy and thread then
    for _, item in ipairs(thread.items) do
      if item.status == "running" then
        busy = true
        break
      end
    end
  end
  if busy then
    S.frame = S.frame % #SPIN + 1
    M.render()
  end
end

---@param thread vimmune.Thread
function M.open(thread)
  S.thread = thread
  if not S.hooked[thread] then
    S.hooked[thread] = true
    thread:on_change(function(t)
      if t == S.thread then
        M.schedule()
      end
    end)
  end
  local buf = ensure_buf()
  if not M.visible() then
    S.footer = nil
    S.win = api.nvim_open_win(buf, true, win_config())
    local wo = vim.wo[S.win]
    wo.wrap = true
    wo.linebreak = true
    wo.breakindent = true
    wo.cursorline = true
    wo.conceallevel = 2
    wo.concealcursor = "nc"
    -- a wrapped last line shows blank, not "@@@"
    wo.fillchars = "eob: ,lastline: "
    wo.winhighlight = "Normal:NormalFloat"
    api.nvim_create_autocmd("VimResized", {
      group = api.nvim_create_augroup("vimmune_ui", { clear = true }),
      callback = function()
        if M.visible() then
          api.nvim_win_set_config(S.win, win_config())
          M.render()
        end
      end,
    })
  else
    api.nvim_set_current_win(S.win)
  end
  if not timer then
    timer = vim.uv.new_timer()
  end
  timer:stop()
  timer:start(100, 100, vim.schedule_wrap(tick))
  M.render()
  api.nvim_win_set_cursor(S.win, { api.nvim_buf_line_count(buf), 0 })
end

function M.close()
  if M.visible() then
    api.nvim_win_close(S.win, true)
  end
  S.win = nil
end

function M.state()
  return S
end

return M
