-- The model picker, laid out like T3 Code's: providers on a rail at the left,
-- search and models in the middle, reasoning effort at the right, all visible
-- at once. Models come live from each CLI; a provider still loading or signed
-- out says so in place.
local D = require("vimmune.ui.draw")

local M = {}

local api = vim.api

local RAIL, SIDE = 6, 27
local STAR = "favorites"

---@class vimmune.PickerRow
---@field provider string
---@field model vimmune.Model
---@field key string

local S = {
  buf = nil, ---@type integer?
  win = nil, ---@type integer?
  search_win = nil, ---@type integer?
  tab = STAR,
  query = "",
  index = 1, -- selected row
  top = 1, -- first visible row
  focus = "models", ---@type "models"|"efforts"
  efforts = {}, ---@type table<string, string> effort picked per model, until <CR>
  catalog = {}, ---@type table<string, vimmune.Model[]>
  errors = {}, ---@type table<string, string>
  rows = {}, ---@type vimmune.PickerRow[]
}

local function provider()
  return require("vimmune.provider")
end

local function config()
  return require("vimmune.config")
end

local function key_of(id, model)
  return id .. "/" .. (model.id or "")
end

local function is_current(row)
  local o = config().options
  return row.provider == o.provider and row.model.id == o.providers[row.provider].model
end

-- The effort shown as picked for a model: yours, else the saved one, else what
-- the model suggests
---@param row vimmune.PickerRow
---@return string?
local function effort_of(row)
  local levels = row.model.efforts
  if #levels == 0 then
    return nil
  end
  local saved = provider().options(row.provider).effort
  for _, e in ipairs({ S.efforts[row.key] or false, saved or false, row.model.default_effort or false, "high" }) do
    if e and vim.tbl_contains(levels, e) then
      return e
    end
  end
  return levels[1]
end

local function collect()
  local rows, favorites = {}, config().favorites()
  for _, id in ipairs(provider().list()) do
    for _, model in ipairs(S.catalog[id] or {}) do
      local row = { provider = id, model = model, key = key_of(id, model) }
      if S.query ~= "" or S.tab == id or (S.tab == STAR and favorites[row.key]) then
        rows[#rows + 1] = row
      end
    end
  end
  if S.query ~= "" then
    -- a search looks everywhere, whatever the rail says
    local texts, by_text = {}, {}
    for _, row in ipairs(rows) do
      local text = provider().get(row.provider).label .. " " .. row.model.name .. " " .. (row.model.id or "")
      texts[#texts + 1], by_text[text] = text, row
    end
    rows = vim.tbl_map(function(text)
      return by_text[text]
    end, vim.fn.matchfuzzy(texts, S.query))
  end
  S.rows = rows
  S.index = math.max(1, math.min(S.index, #rows))
end

local LABELS = { xhigh = "Extra high" }
local function effort_label(e)
  return LABELS[e] or (e:sub(1, 1):upper() .. e:sub(2))
end

-- What the list says when it has no rows
local function empty_text()
  if S.query ~= "" then
    return { "No model matches", "" }
  elseif S.tab == STAR then
    return { "No favorites yet", "* stars a model" }
  elseif S.errors[S.tab] then
    return { "Not available", S.errors[S.tab] }
  end
  return { "Loading models…", "" }
end

-- The rail has only glyphs, so the title says whose models these are
local function title()
  local p = provider().get(S.tab)
  local whose = S.query ~= "" and "every provider" or p and p.label or "favorites"
  return (" Model for the next audits · %s "):format(whose)
end

-- A narrow screen has no room for the reasoning column
local function layout()
  local width = math.min(84, vim.o.columns - 4)
  local height = math.min(18, vim.o.lines - 6)
  local side = width >= 60
  return width, height, width - RAIL - (side and SIDE + 4 or 2), side
end

local function render()
  if not (S.win and api.nvim_win_is_valid(S.win)) then
    return
  end
  local width, height, list_w, side = layout()
  local shown = height - 2
  if S.index < S.top then
    S.top = S.index
  elseif S.index >= S.top + shown then
    S.top = S.index - shown + 1
  end
  S.top = math.max(1, math.min(S.top, math.max(1, #S.rows - shown + 1)))

  local rail = {}
  local tabs = vim.list_extend({ STAR }, provider().list())
  for i, id in ipairs(tabs) do
    local p = provider().get(id)
    rail[i * 2 - 1] = {
      p and p.icon or "★",
      (p and S.errors[id]) and "VimmuneDim" or p and p.hl or "VimmuneStar",
      id == S.tab and S.query == "",
    }
  end

  local picked = S.rows[S.index]
  local levels = picked and picked.model.efforts or {}
  local effort = picked and effort_of(picked)
  local favorites = config().favorites()
  local notes = #S.rows == 0 and empty_text() or {}

  local L = D.Lines.new(width)
  local sep = { "│ ", "VimmuneGutter" }
  for line = 1, height do
    local r = rail[line]
    local chunks = {
      { "  " .. (r and r[1] or " ") .. " ", r and r[2] or nil },
      { r and r[3] and "▌" or " ", "VimmuneStar" },
      { " " },
      sep,
    }

    -- middle: search, then the models
    if line == 1 then
      local empty = S.query == ""
      chunks[#chunks + 1] = { D.pad("/ " .. (empty and "Search models…" or S.query), list_w), empty and "VimmuneDim" or nil }
    elseif line == 2 then
      chunks[#chunks + 1] = { string.rep("─", list_w - 1) .. " ", "VimmuneGutter" }
    else
      local i = S.top + line - 3
      local row = S.rows[i]
      if row then
        local on = i == S.index
        local hl = on and S.focus == "models" and "VimmuneSelected" or nil
        local p = provider().get(row.provider)
        local digit = i - S.top + 1
        local tail = (favorites[row.key] and "★ " or "  ") .. (digit <= 9 and tostring(digit) or " ") .. " "
        local name = D.clip(row.model.name, list_w - 10)
        local mark = is_current(row) and " ✓" or ""
        chunks[#chunks + 1] = { on and "›" or " ", "VimmuneKey" }
        chunks[#chunks + 1] = { p.icon .. " ", p.hl }
        chunks[#chunks + 1] = { name, hl or (on and "VimmuneTitle" or nil) }
        chunks[#chunks + 1] = { mark, hl or "VimmuneOk" }
        chunks[#chunks + 1] = {
          string.rep(" ", math.max(1, list_w - 3 - api.nvim_strwidth(name .. mark) - api.nvim_strwidth(tail))) .. tail,
          hl or "VimmuneDim",
        }
      else
        local text = D.clip(notes[line - 3] or "", list_w - 3)
        chunks[#chunks + 1] = { D.pad("  " .. text, list_w), line == 4 and "VimmuneTitle" or "VimmuneDim" }
      end
    end

    -- right: the efforts that model takes
    chunks[#chunks + 1] = side and sep or { "" }
    if not side then
      levels = {}
    elseif line == 1 then
      local whose = D.clip(picked and picked.model.name or "", SIDE - 12)
      chunks[#chunks + 1] = { "Reasoning" .. string.rep(" ", SIDE - 10 - api.nvim_strwidth(whose)) .. whose, "VimmuneDim" }
    elseif line == 2 then
      chunks[#chunks + 1] = { string.rep("─", SIDE - 1), "VimmuneGutter" }
    elseif levels[line - 2] then
      local e = levels[line - 2]
      local on = e == effort
      chunks[#chunks + 1] = { on and "› " or "  ", "VimmuneKey" }
      chunks[#chunks + 1] = {
        D.pad(effort_label(e), 11),
        on and (S.focus == "efforts" and "VimmuneSelected" or "VimmuneTitle") or nil,
      }
      chunks[#chunks + 1] = { on and " ✓" or picked.model.default_effort == e and " default" or "", on and "VimmuneOk" or "VimmuneDim" }
    elseif line == 3 and picked then
      chunks[#chunks + 1] = { "  Not adjustable", "VimmuneDim" }
    end
    L:add(chunks)
  end
  D.paint(S.buf, L)
  api.nvim_win_set_config(S.win, { title = title(), title_pos = "center" })
  -- the cursor sits on the selection, so screen readers and plugins follow it
  local line = #S.rows == 0 and 1 or S.index - S.top + 3
  api.nvim_win_set_cursor(S.win, { math.min(line, height), 0 })
end

local function refresh()
  collect()
  render()
end

local function close()
  local win, search = S.win, S.search_win
  S.win, S.search_win = nil, nil
  for _, w in ipairs({ search or false, win or false }) do
    if w and api.nvim_win_is_valid(w) then
      api.nvim_win_close(w, true)
    end
  end
  require("vimmune.ui").dim(false)
end

local function choose()
  local row = S.rows[S.index]
  if not row then
    return
  end
  local p, effort = provider().get(row.provider), effort_of(row)
  config().select(row.provider, row.model.id, effort, row.model.name)
  close()
  require("vimmune.status").changed() -- the pages show the picked model
  vim.notify(
    ("vimmune: the next audits run on %s · %s%s"):format(p.label, row.model.name, effort and (" · " .. effort) or ""),
    vim.log.levels.INFO
  )
end

local function move(step)
  local row = S.rows[S.index]
  if S.focus == "efforts" and row then
    local levels = row.model.efforts
    local i = vim.fn.index(levels, effort_of(row)) + 1 + step
    S.efforts[row.key] = levels[math.max(1, math.min(i, #levels))]
  else
    S.index = math.max(1, math.min(S.index + step, #S.rows))
  end
  render()
end

local function set_focus(focus)
  local row = S.rows[S.index]
  local _, _, _, side = layout()
  S.focus = side and focus == "efforts" and row and #row.model.efforts > 0 and "efforts" or "models"
  render()
end

-- Puts the selection on the model in use, or on the first one
local function select_current()
  S.index, S.top = 1, 1
  for i, row in ipairs(S.rows) do
    if is_current(row) then
      S.index = i
    end
  end
end

local function set_tab(id)
  S.tab, S.query, S.focus = id, "", "models"
  collect()
  select_current()
  render()
end

local function step_tab(dir)
  local tabs = vim.list_extend({ STAR }, provider().list())
  set_tab(tabs[(vim.fn.index(tabs, S.tab) + dir) % #tabs + 1])
end

local function star()
  local row = S.rows[S.index]
  if row then
    config().toggle_favorite(row.key)
    refresh()
  end
end

-- The search line becomes editable while you type; the list filters live
---@param first? string the letter that started it
local function search(first)
  local _, _, list_w = layout()
  if first then
    S.query, S.index, S.top = first, 1, 1
    refresh()
  end
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].filetype = "vimmune_search"
  vim.b[buf].completion = false -- blink.cmp and friends
  api.nvim_buf_set_lines(buf, 0, -1, false, { S.query })
  S.focus = "models"
  S.search_win = api.nvim_open_win(buf, true, {
    relative = "win",
    win = S.win,
    row = 0,
    col = RAIL + 4,
    width = list_w - 2,
    height = 1,
    style = "minimal",
    border = "none",
    zindex = 81,
  })
  vim.wo[S.search_win].winfixbuf = true
  vim.wo[S.search_win].winhighlight = "Normal:NormalFloat"
  local function leave()
    vim.cmd.stopinsert()
    local win = S.search_win
    S.search_win = nil
    if win and api.nvim_win_is_valid(win) then
      api.nvim_win_close(win, true)
    end
    if S.win and api.nvim_win_is_valid(S.win) then
      api.nvim_set_current_win(S.win)
    end
    render()
  end
  api.nvim_create_autocmd({ "TextChangedI", "TextChanged" }, {
    buffer = buf,
    callback = function()
      S.query = vim.trim(api.nvim_get_current_line())
      S.index, S.top = 1, 1
      refresh()
    end,
  })
  local function map(keys, fn)
    for _, lhs in ipairs(keys) do
      vim.keymap.set({ "i", "n" }, lhs, fn, { buffer = buf, nowait = true, silent = true })
    end
  end
  map({ "<CR>" }, function()
    leave()
    choose()
  end)
  map({ "<Esc>", "<C-c>" }, function()
    S.query = ""
    refresh()
    leave()
  end)
  map({ "<Tab>" }, leave)
  map({ "<Down>", "<C-n>", "<C-j>" }, function()
    move(1)
  end)
  map({ "<Up>", "<C-p>", "<C-k>" }, function()
    move(-1)
  end)
  vim.cmd.startinsert({ bang = true })
end

local function keymaps()
  local function call(fn, ...)
    local args = { ... }
    return function()
      fn(unpack(args))
    end
  end
  local maps = {
    j = { call(move, 1), "Next" },
    k = { call(move, -1), "Previous" },
    l = { call(set_focus, "efforts"), "Reasoning" },
    h = { call(set_focus, "models"), "Models" },
    ["<Tab>"] = { call(step_tab, 1), "Next provider" },
    ["<S-Tab>"] = { call(step_tab, -1), "Previous provider" },
    ["<CR>"] = { choose, "Use this model" },
    ["/"] = { call(search), "Search" },
    i = { call(search), "Search" },
    ["*"] = { star, "Star" },
    q = { close, "Close" },
    ["<Esc>"] = {
      function()
        if S.query ~= "" then
          return set_tab(S.tab)
        end
        close()
      end,
      "Clear the search, or close",
    },
  }
  maps["<Down>"], maps["<Up>"], maps["<Right>"], maps["<Left>"] = maps.j, maps.k, maps.l, maps.h
  -- any other letter starts a search with it
  for c in ("abcdefghijklmnopqrstuvwxyz"):gmatch(".") do
    maps[c] = maps[c] or { call(search, c), "Search" }
    maps[c:upper()] = { call(search, c), "Search" }
  end
  for i = 1, 9 do
    maps[tostring(i)] = {
      function()
        local at = S.top + i - 1
        local _, height = layout()
        if i <= height - 2 and S.rows[at] then
          S.index = at
          choose()
        end
      end,
      "Use model " .. i,
    }
  end
  return maps
end

local function load()
  for _, id in ipairs(provider().list()) do
    S.errors[id] = nil
    provider().models(id, function(models, err)
      S.catalog[id] = models
      S.errors[id] = not models and (err or "no models") or nil
      local had = #S.rows
      collect()
      if had == 0 then
        select_current()
      end
      render()
    end)
  end
end

function M.open()
  if S.win and api.nvim_win_is_valid(S.win) then
    return api.nvim_set_current_win(S.win)
  end
  S.tab = next(config().favorites()) and STAR or config().options.provider
  S.query, S.index, S.top, S.focus, S.efforts, S.rows = "", 1, 1, "models", {}, {}
  local width, height, _, side = layout()
  local buf = D.buffer("vimmune_picker", keymaps())
  S.buf = buf
  vim.bo[buf].bufhidden = "wipe"
  local footer = { { " ", "FloatBorder" } }
  local keys = { { "<Tab>", "provider" }, { "a-z", "search" }, { "*", "star" }, { "<CR>", "use" } }
  if side then
    table.insert(keys, 2, { "h l", "reasoning" })
  end
  for _, k in ipairs(keys) do
    footer[#footer + 1] = { k[1], "VimmuneKey" }
    footer[#footer + 1] = { " " .. k[2] .. "  ", "FloatFooter" }
  end
  S.win = api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.floor((vim.o.columns - width) / 2),
    style = "minimal",
    border = "rounded",
    title = title(),
    title_pos = "center",
    footer = footer,
    footer_pos = "center",
    zindex = 80,
  })
  vim.wo[S.win].winfixbuf = true
  vim.wo[S.win].wrap = false
  vim.wo[S.win].winhighlight = "Normal:NormalFloat"
  api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(S.win),
    once = true,
    callback = close,
  })
  require("vimmune.ui").dim(true)
  load()
  collect()
  select_current()
  render()
end

return M
