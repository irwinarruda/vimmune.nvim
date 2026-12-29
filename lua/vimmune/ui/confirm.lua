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

-- `lines` as a function is called again on every status change, and has to
-- return as many lines each time
---@param q {title: string, lines?: table[]|fun(): table[], choices: vimmune.Choice[], cancel?: string, apart?: vimmune.Choice}
function M.open(q)
  local choices = vim.list_extend({}, q.choices)
  choices[#choices + 1] = { key = "q", label = q.cancel or "Cancel", run = function() end }

  local all = vim.list_extend({ q.apart }, choices)

  local live = type(q.lines) == "function"
  local lines = live and q.lines() or q.lines or {}
  local width = api.nvim_strwidth(q.title) + 4
  for _, chunks in ipairs(lines) do
    width = math.max(width, D.width(chunks) + (live and 10 or 3)) -- room for a longer state
  end
  for _, c in ipairs(all) do
    width = math.max(width, api.nvim_strwidth(c.label) + 8)
  end
  width = math.min(width, vim.o.columns - 4)

  local first = #lines > 0 and #lines + 3 or 2
  local last = first + #choices - 1
  local function build()
    local L = D.Lines.new(width)
    L:add({})
    for _, chunks in ipairs(lines) do
      L:add(D.fit(chunks, width))
    end
    if #lines > 0 then
      L:add({})
    end
    for _, c in ipairs(choices) do
      L:add({ { "  " .. c.key, "VimmuneKey" }, { "  " .. c.label, c.hl } })
    end
    if q.apart then
      L:add({})
      L:add({ { "  " .. q.apart.key, "VimmuneKey" }, { "  " .. q.apart.label, q.apart.hl } })
    end
    return L
  end

  local win
  local function close()
    if win and api.nvim_win_is_valid(win) then
      api.nvim_win_close(win, true)
    end
    win = nil
  end
  local function choose(c)
    if win then
      close()
      c.run()
    end
  end
  local cancel = choices[#choices]
  local maps = {
    ["<CR>"] = {
      function()
        choose(choices[api.nvim_win_get_cursor(win)[1] - first + 1] or choices[1])
      end,
      "Choose",
    },
    ["<Esc>"] = {
      function()
        choose(cancel)
      end,
      "Cancel",
    },
  }
  for _, c in ipairs(all) do
    maps[c.key] = {
      function()
        choose(c)
      end,
      c.label,
    }
  end
  local buf = D.buffer("vimmune_confirm", maps)
  vim.bo[buf].bufhidden = "wipe"
  local L = build()
  D.paint(buf, L)
  win = api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = #L.lines,
    row = math.max(0, math.floor((vim.o.lines - #L.lines) / 2) - 1),
    col = math.floor((vim.o.columns - width) / 2),
    style = "minimal",
    border = "rounded",
    title = " " .. q.title .. " ",
    title_pos = "center",
    zindex = 90,
  })
  vim.wo[win].cursorline = true
  vim.wo[win].winhighlight = "Normal:NormalFloat"
  api.nvim_win_set_cursor(win, { first, 2 })
  if live then
    api.nvim_create_autocmd("User", {
      pattern = "VimmuneStatus",
      callback = function()
        if not win then
          return true
        end
        vim.schedule(function()
          if win and api.nvim_win_is_valid(win) then
            lines = q.lines()
            D.paint(buf, build())
          end
        end)
      end,
    })
  end
  -- <CR> only ever reaches the listed choices; the one apart needs its key
  api.nvim_create_autocmd("CursorMoved", {
    buffer = buf,
    callback = function()
      local line = win and api.nvim_win_get_cursor(win)[1]
      if line and (line < first or line > last) then
        api.nvim_win_set_cursor(win, { math.max(first, math.min(line, last)), 2 })
      end
    end,
  })
end

return M
