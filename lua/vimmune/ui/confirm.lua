-- A small question in the middle of the screen. Its own window rather than
-- vim.ui.select, because it opens above :Lazy and shows what it asks about.
local D = require("vimmune.ui.draw")

local M = {}

local api = vim.api

---@class vimmune.Choice
---@field key string
---@field label string
---@field hl? string
---@field run fun()

---@class vimmune.Question
---@field title string
---@field lines? table[]
---@field choices vimmune.Choice[]
---@field cancel? string
---@field apart? vimmune.Choice needs its own key: <CR> never picks it

local CANCEL = "q"

---@param q vimmune.Question|fun(): vimmune.Question a function is asked again on every status change
function M.open(q)
  local ask = type(q) == "function" and q or nil
  local buf, win
  local rows, now = {}, {} ---@type table<integer, vimmune.Choice>, table<string, vimmune.Choice>

  local function choose(c)
    if c and win then
      local w = win
      win = nil
      if api.nvim_win_is_valid(w) then
        api.nvim_win_close(w, true)
      end
      c.run()
    end
  end
  local function row()
    return rows[api.nvim_win_get_cursor(win)[1]]
  end

  local function draw()
    q = ask and ask() or q
    local lines = q.lines or {}
    local choices = vim.list_extend({}, q.choices)
    choices[#choices + 1] = { key = CANCEL, label = q.cancel or "Cancel", run = function() end }
    local all = vim.list_extend({ q.apart }, choices)

    local width = api.nvim_strwidth(q.title) + 4
    for _, chunks in ipairs(lines) do
      width = math.max(width, D.width(chunks) + 3)
    end
    for _, c in ipairs(all) do
      width = math.max(width, api.nvim_strwidth(c.label) + 8)
    end
    -- never narrower than it was, so it does not twitch
    width = math.min(math.max(width, win and api.nvim_win_get_width(win) or 0), vim.o.columns - 4)

    local L = D.Lines.new(width)
    L:add({})
    for _, chunks in ipairs(lines) do
      L:add(D.fit(chunks, width))
    end
    if #lines > 0 then
      L:add({})
    end
    local on = win and row()
    rows, now = {}, {}
    local cursor
    for _, c in ipairs(choices) do
      local l = L:add({ { "  " .. c.key, "VimmuneKey" }, { "  " .. c.label, c.hl } }) + 1
      rows[l] = c
      cursor = (not cursor or on and on.key == c.key) and l or cursor
    end
    if q.apart then
      L:add({})
      L:add({ { "  " .. q.apart.key, "VimmuneKey" }, { "  " .. q.apart.label, q.apart.hl } })
    end
    buf = buf or D.buffer("vimmune_confirm", {})
    for _, c in ipairs(all) do
      now[c.key] = c
      vim.keymap.set("n", c.key, function()
        choose(now[c.key])
      end, { buffer = buf, nowait = true, silent = true, desc = c.label })
    end
    D.paint(buf, L)
    local conf = {
      relative = "editor",
      width = width,
      height = math.min(#L.lines, vim.o.lines - 4),
      row = math.max(0, math.floor((vim.o.lines - #L.lines) / 2) - 1),
      col = math.floor((vim.o.columns - width) / 2),
      title = " " .. q.title .. " ",
      title_pos = "center",
    }
    if win then
      api.nvim_win_set_config(win, conf)
    else
      vim.bo[buf].bufhidden = "wipe"
      win = api.nvim_open_win(buf, true, vim.tbl_extend("error", conf, { style = "minimal", border = "rounded", zindex = 90 }))
      vim.wo[win].winfixbuf = true
      vim.wo[win].cursorline = true
      vim.wo[win].winhighlight = "Normal:NormalFloat"
    end
    -- a list too long for the screen starts at its top
    api.nvim_win_set_cursor(win, { #q.choices == 0 and #L.lines > conf.height and 1 or cursor, 2 })
  end
  draw()

  vim.keymap.set("n", "<CR>", function()
    choose(row())
  end, { buffer = buf, nowait = true, silent = true, desc = "Choose" })
  vim.keymap.set("n", "<Esc>", function()
    choose(now[CANCEL])
  end, { buffer = buf, nowait = true, silent = true, desc = "Cancel" })
  api.nvim_create_autocmd("CursorMoved", {
    buffer = buf,
    callback = function()
      -- a list taller than the window has to scroll
      local fits = win and api.nvim_buf_line_count(buf) <= api.nvim_win_get_height(win)
      if fits and not row() then
        local first, last = math.huge, 0
        for l in pairs(rows) do
          first, last = math.min(first, l), math.max(last, l)
        end
        local line = api.nvim_win_get_cursor(win)[1]
        api.nvim_win_set_cursor(win, { math.max(first, math.min(line, last)), 2 })
      end
    end,
  })
  if ask then
    api.nvim_create_autocmd("User", {
      pattern = "VimmuneStatus",
      callback = function()
        vim.schedule(function()
          if win and api.nvim_win_is_valid(win) then
            draw()
          end
        end)
        return not win
      end,
    })
  end
end

return M
