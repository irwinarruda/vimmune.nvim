-- Drawing helpers shared by every vimmune window: highlight groups, a line
-- builder that collects text and highlights, and small formatters.
local M = {}

local api = vim.api
local ns = api.nvim_create_namespace("vimmune")
local SPIN = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

M.RISK_HL = { none = "VimmuneOk", low = "VimmuneInfo", medium = "VimmuneWarn", high = "VimmuneError", critical = "VimmuneError" }

---@param n integer
function M.spinner(n)
  return SPIN[n % #SPIN + 1]
end

function M.colors()
  local groups = {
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
    VimmuneTab = "CursorLine",
    VimmuneTabActive = "Visual",
    VimmuneSelected = "Visual",
    VimmuneLocked = "Comment", -- :Lazy's Update button while audits are missing
    VimmuneClaude = { fg = "#d97757", ctermfg = 173 },
    VimmuneCodex = "Normal",
    VimmuneAgy = { fg = "#5b9bf8", ctermfg = 75 },
    VimmuneStar = { fg = "#e8b339", ctermfg = 178 },
  }
  for group, look in pairs(groups) do
    local hl = type(look) == "table" and vim.deepcopy(look) or { link = look }
    hl.default = true
    api.nvim_set_hl(0, group, hl)
  end
end

-- Line builder: each line is a list of {text, hl} chunks
---@class vimmune.Lines
local Lines = {}
Lines.__index = Lines

function Lines.new(width)
  return setmetatable({ lines = {}, hls = {}, marks = {}, right = {}, rows = {}, width = width }, Lines)
end

---@param chunks {[1]: string, [2]?: string|string[]}[]
---@param meta? table
function Lines:add(chunks, meta)
  local parts, col = {}, 0
  local lnum = #self.lines
  for _, c in ipairs(chunks) do
    local text = (c[1] or ""):gsub("[\r\n]", " ")
    for _, hl in ipairs(#text > 0 and (type(c[2]) == "table" and c[2] or { c[2] }) or {}) do
      self.hls[#self.hls + 1] = { lnum, col, col + #text, hl }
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

---@param text string
---@return string[]
function M.wrap(text, width)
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

function M.short(hash)
  return hash and hash:sub(1, 7) or "???????"
end

-- cut the last chunk so the row stays on one screen line
function M.fit(chunks, width)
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

function M.tokens(n)
  if not n then
    return nil
  end
  return n >= 1000 and ("%.1fk"):format(n / 1000) or tostring(n)
end

function M.duration(ms)
  local s = math.floor(ms / 1000)
  if s < 60 then
    return s .. "s"
  end
  return ("%d:%02d"):format(math.floor(s / 60), s % 60)
end

function M.plural(n, word)
  return ("%d %s%s"):format(n, word, n == 1 and "" or "s")
end


function M.pad(text, width)
  return text .. string.rep(" ", math.max(0, width - api.nvim_strwidth(text)))
end

-- Cuts text to a number of cells
function M.clip(text, width)
  if api.nvim_strwidth(text) <= width then
    return text
  end
  while #text > 0 and api.nvim_strwidth(text) > width - 1 do
    text = vim.fn.strcharpart(text, 0, vim.fn.strchars(text) - 1)
  end
  return width > 0 and (text .. "…") or ""
end

function M.width(chunks)
  local n = 0
  for _, c in ipairs(chunks) do
    n = n + api.nvim_strwidth(c[1])
  end
  return n
end

-- "today 14:02", "yesterday", "2026-12-13"
---@param time integer
function M.when(time)
  local day = os.date("%Y-%m-%d", time)
  if day == os.date("%Y-%m-%d") then
    return "today " .. os.date("%H:%M", time)
  elseif day == os.date("%Y-%m-%d", os.time() - 86400) then
    return "yesterday"
  end
  return day --[[@as string]]
end

-- Findings and red flags, the same way everywhere
---@param L vimmune.Lines
function M.verdict(L, v, indent, meta)
  local pad = string.rep(" ", indent)
  for _, line in ipairs(M.wrap(v.summary or "", L.width - indent - 2)) do
    L:add({ { pad .. line } }, meta)
  end
  for _, f in ipairs(v.findings or {}) do
    if type(f) == "table" then
      local hl = M.RISK_HL[f.severity] or "VimmuneWarn"
      L:add({
        { pad .. "⚑ " .. tostring(f.severity or "?"), hl },
        { "  " .. tostring(f.category or ""), "VimmuneWarn" },
        { "  " .. tostring(f.file or "?") .. (f.line and (":" .. tostring(f.line)) or ""), "VimmuneDetail" },
      }, meta)
      for _, line in ipairs(M.wrap(tostring(f.detail or ""), L.width - indent - 4)) do
        L:add({ { pad .. "  " .. line, "VimmuneDim" } }, meta)
      end
    end
  end
end

---@param L vimmune.Lines
function M.commits(L, commits, indent, meta)
  for i, c in ipairs(commits or {}) do
    if i > 12 then
      L:add({ { string.rep(" ", indent) .. ("… %d more commits"):format(#commits - 12), "VimmuneDim" } }, meta)
      break
    end
    L:add(
      M.fit({
        { string.rep(" ", indent) .. c.short, "VimmuneCommit" },
        { " " .. c.date .. " " .. c.author, "VimmuneDim" },
        { "  " .. c.subject },
      }, L.width),
      meta
    )
  end
end

---@param L vimmune.Lines
function M.signals(L, signals, indent, meta)
  for i, s in ipairs(signals or {}) do
    if i > 20 then
      L:add({ { string.rep(" ", indent) .. ("… %d more hits"):format(#signals - 20), "VimmuneDim" } }, meta)
      break
    end
    L:add(
      M.fit({
        { string.rep(" ", indent) .. "⚑ " .. s.label, "VimmuneWarn" },
        { "  " .. s.file .. (s.line and (":" .. s.line) or ""), "VimmuneDetail" },
        { s.text and ("  " .. vim.trim(s.text)) or "", "VimmuneDim" },
      }, L.width),
      meta
    )
  end
end

-- Writes a built page into its buffer
---@param buf integer
---@param L vimmune.Lines
---@param dim? boolean one quiet color for everything
function M.paint(buf, L, dim)
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, L.lines)
  vim.bo[buf].modifiable = false
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, h in ipairs(L.hls) do
    api.nvim_buf_set_extmark(buf, ns, h[1], h[2], { end_col = h[3], hl_group = h[4], priority = 200 })
  end
  for _, m in ipairs(L.marks) do
    api.nvim_buf_set_extmark(buf, ns, m[1], m[2], m[3])
  end
  for i, line in ipairs(dim and L.lines or {}) do
    api.nvim_buf_set_extmark(buf, ns, i - 1, 0, { end_col = #line, hl_group = "VimmuneDim", priority = 300 })
  end
  for _, r in ipairs(L.right) do
    for _, chunk in ipairs(dim and r[2] or {}) do
      chunk[2] = "VimmuneDim"
    end
    api.nvim_buf_set_extmark(buf, ns, r[1], 0, { virt_text = r[2], virt_text_pos = "right_align", hl_mode = "combine", priority = 200 })
  end
end

---@param name string
---@param keymaps table<string, {[1]: fun(), [2]: string}>
function M.buffer(name, keymaps)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = name
  vim.bo[buf].modifiable = false
  for lhs, map in pairs(keymaps) do
    vim.keymap.set("n", lhs, map[1], { buffer = buf, nowait = true, silent = true, desc = map[2] })
  end
  return buf
end

M.Lines = Lines

return M
