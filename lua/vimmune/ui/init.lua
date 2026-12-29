-- vimmune's window: one float above :Lazy that shows either the hub (every
-- update, plugin and past audit) or the thread of one audit.
--
-- A page builds its lines from scratch on every change (throttled); this file
-- paints them, keeps the cursor on the row it was on, and turns the spinners.
local D = require("vimmune.ui.draw")

local M = {}

local api = vim.api

---@class vimmune.Page
---@field buf fun(): integer
---@field build fun(width: integer, spin: string): vimmune.Lines
---@field footer fun(): {[1]: string, [2]: string}[]
---@field busy fun(): boolean something on it moves
---@field follow? boolean stay on the last line when the cursor is there
---@field rows? table<integer, {key: string}> what each line belongs to

local S = {
  win = nil, ---@type integer?
  page = "hub", ---@type "hub"|"thread"
  frame = 0,
  pending = false,
  footer = nil,
  dim = false,
}

---@return vimmune.Page
local function page()
  return require("vimmune.ui." .. S.page)
end

local function cfg()
  return require("vimmune.config").options.ui
end

M.colors = D.colors

function M.visible()
  return S.win ~= nil and api.nvim_win_is_valid(S.win)
end

-- The way out and the list of keys always fit; the others go in the order they
-- are given for as long as there is room
local function footer(keys)
  local always = { { "q", S.page == "hub" and "close" or "back" }, { "?", "keys" } }
  local function size(k)
    return api.nvim_strwidth(k[1] .. " " .. k[2] .. "  ")
  end
  local room = api.nvim_win_get_width(S.win) - 4 - size(always[1]) - size(always[2])
  local ret = { { " ", "FloatBorder" } }
  local function add(k)
    ret[#ret + 1] = { k[1], "VimmuneKey" }
    ret[#ret + 1] = { " " .. k[2] .. "  ", "FloatFooter" }
  end
  for _, k in ipairs(keys) do
    room = room - size(k)
    if room < 0 then
      break
    end
    add(k)
  end
  vim.tbl_map(add, always)
  return ret
end

-- The row under the cursor
---@return table
function M.row()
  if not M.visible() then
    return {}
  end
  return (page().rows or {})[api.nvim_win_get_cursor(S.win)[1]] or {}
end

-- Line of a row, by its key
---@param key string
---@return integer?
function M.find(key)
  for l = 1, api.nvim_buf_line_count(page().buf()) do
    local r = (page().rows or {})[l]
    if r and r.key == key then
      return l
    end
  end
end

function M.render()
  if not M.visible() then
    return
  end
  local p = page()
  local buf = p.buf()
  local cursor = api.nvim_win_get_cursor(S.win)
  local follow = p.follow and cursor[1] >= api.nvim_buf_line_count(buf) - 1
  local here = (p.rows or {})[cursor[1]]
  local offset = here and here.key and cursor[1] - (M.find(here.key) or cursor[1]) or 0

  local L = p.build(api.nvim_win_get_width(S.win), D.spinner(S.frame))
  D.paint(buf, L, S.dim)
  p.rows = L.rows

  local line = cursor[1]
  if follow then
    line = #L.lines
  elseif here and here.key then
    line = (M.find(here.key) or line - offset) + offset
    -- what it had unfolded can shrink: stay on it
    while line > 1 and M.find(here.key) and (L.rows[line] or {}).key ~= here.key do
      line = line - 1
    end
  end
  api.nvim_win_set_cursor(S.win, { math.max(1, math.min(line, #L.lines)), follow and 0 or cursor[2] })

  if cfg().border ~= "none" then
    local f = footer(p.footer())
    local key = vim.inspect(f)
    if key ~= S.footer then
      S.footer = key
      api.nvim_win_set_config(S.win, { footer = f, footer_pos = "center" })
    end
  end
end

-- Fades the page while something else is in front of it
---@param on boolean
function M.dim(on)
  S.dim = on
  M.render()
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
  local o = cfg()
  local function size(max, v)
    return v > 1 and math.min(v, max) or math.floor(max * v)
  end
  -- small terminals get the whole width
  local width = vim.o.columns < 100 and vim.o.columns - 2 or size(vim.o.columns, o.size.width)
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

local timer
local function tick()
  if not M.visible() then
    if timer then
      timer:stop()
    end
  elseif page().busy() then
    S.frame = S.frame + 1
    M.render()
  end
end

local function open_window()
  if M.visible() then
    return api.nvim_set_current_win(S.win)
  end
  S.footer = nil
  S.win = api.nvim_open_win(page().buf(), true, win_config())
  local group = api.nvim_create_augroup("vimmune_ui", { clear = true })
  api.nvim_create_autocmd("VimResized", {
    group = group,
    callback = function()
      if M.visible() then
        api.nvim_win_set_config(S.win, win_config())
        M.render()
      end
    end,
  })
  api.nvim_create_autocmd("User", { group = group, pattern = "VimmuneStatus", callback = M.schedule })
  timer = timer or vim.uv.new_timer()
  timer:stop()
  timer:start(100, 100, vim.schedule_wrap(tick))
end

---@param name "hub"|"thread"
local function show(name)
  S.page = name
  open_window()
  local wo = vim.wo[S.win]
  wo.winfixbuf = false
  api.nvim_win_set_buf(S.win, page().buf())
  wo.winfixbuf = true -- <C-o> must not bring one of your files in here
  wo.wrap = name == "thread"
  wo.linebreak = true
  wo.breakindent = true
  wo.cursorline = true
  wo.conceallevel = 2
  wo.concealcursor = "nc"
  -- a wrapped last line shows blank, not "@@@"
  wo.fillchars = "eob: ,lastline: "
  wo.winhighlight = "Normal:NormalFloat"
  M.render()
end

---@param opts? {tab?: "plugins"|"history", focus?: string}
function M.hub(opts)
  opts = opts or {}
  require("vimmune.lazy").refresh()
  local hub = require("vimmune.ui.hub")
  hub.enter(opts)
  show("hub")
  local line = opts.focus and M.find(opts.focus) or (not hub.visited and hub.first_row())
  hub.visited = true
  if line then
    api.nvim_win_set_cursor(S.win, { line, 0 })
  end
end

---@param thread vimmune.Thread
function M.thread(thread)
  local t = require("vimmune.ui.thread")
  t.enter(thread)
  show("thread")
  -- a live audit starts at its newest line, a finished one at its verdict
  local line = not thread:active() and M.find("verdict") or api.nvim_buf_line_count(t.buf())
  api.nvim_win_set_cursor(S.win, { line, 0 })
  if not thread:active() then
    api.nvim_win_call(S.win, function()
      vim.fn.winrestview({ topline = 1 })
    end)
  end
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

-- Shared by both pages ------------------------------------------------------

-- The picked model, for headers: glyph, name and effort
---@param options table provider options
---@param id string
---@param model? string what the CLI reported
function M.model_chunks(options, id, model)
  local p = require("vimmune.provider").get(id)
  local name = options.name or model or options.model or "default model"
  return {
    { p.icon .. " ", p.hl },
    { name, "VimmuneTitle" },
    { options.effort and (" · " .. options.effort) or "", "VimmuneDim" },
    { " " },
  }
end

-- The diff of an update, straight from git: it works for any audit, however old
---@param name string
---@param from? string
---@param to? string
function M.diff(name, from, to)
  local plugin = require("vimmune.lazy").get(name)
  if not (plugin and from and to) then
    return vim.notify("vimmune: no update here to show a diff of", vim.log.levels.INFO)
  end
  local git, tmp = require("vimmune.git"), vim.fn.tempname()
  git.async(function()
    return git.change(plugin.dir, from, to, tmp .. "/tree", tmp).diff
  end, function(err, diff)
    vim.fn.delete(tmp, "rf")
    if err then
      return vim.notify("vimmune: no diff: " .. err, vim.log.levels.ERROR)
    end
    vim.cmd.tabnew()
    local buf = api.nvim_get_current_buf()
    api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(diff, "\n", { plain = true }))
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "wipe"
    vim.bo[buf].modifiable = false
    vim.bo[buf].filetype = "diff"
    pcall(api.nvim_buf_set_name, buf, ("vimmune://%s/%s..%s"):format(name, D.short(from), D.short(to)))
  end)
end

---@param list {[1]: string, [2]: string}[]
function M.help(list)
  local lines = {}
  for _, h in ipairs(list) do
    lines[#lines + 1] = { { "  " .. D.pad(h[1], 14), "VimmuneKey" }, { h[2] } }
  end
  require("vimmune.ui.confirm").open({ title = "Keys", lines = lines, choices = {}, cancel = "Close" })
end

return M
