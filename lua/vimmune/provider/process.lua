-- A child process that speaks newline-delimited JSON on stdio. Both adapters
-- sit on top of this: Claude Code's stream-json and Codex's app-server.
local M = {}

---@class vimmune.Process
---@field send fun(msg: table)
---@field close_stdin fun()
---@field kill fun()
---@field alive fun(): boolean

---@param cmd string[]
---@param opts {cwd?: string, env?: table<string, string>, on_message: fun(msg: table), on_line?: fun(line: string), on_exit: fun(code: integer, stderr: string)}
---@return vimmune.Process? proc, string? err
function M.spawn(cmd, opts)
  local partial = {} -- pieces of a line that has not ended yet
  local stderr = {}
  local exited = false

  local function on_stdout(_, data)
    if not data then
      return
    end
    local lines = {}
    local start = 1
    while true do
      local nl = data:find("\n", start, true)
      if not nl then
        break
      end
      partial[#partial + 1] = data:sub(start, nl - 1)
      lines[#lines + 1] = table.concat(partial)
      partial = {}
      start = nl + 1
    end
    if start <= #data then
      partial[#partial + 1] = data:sub(start)
    end
    if #lines > 0 then
      -- stdio callbacks run in a fast context; hop to the main loop in order
      vim.schedule(function()
        for _, line in ipairs(lines) do
          if line ~= "" then
            local ok, msg = pcall(vim.json.decode, line, { luanil = { object = true, array = true } })
            if ok and type(msg) == "table" then
              opts.on_message(msg)
            elseif opts.on_line then
              opts.on_line(line)
            end
          end
        end
      end)
    end
  end

  local ok, proc = pcall(vim.system, cmd, {
    cwd = opts.cwd,
    env = opts.env,
    stdin = true,
    text = true,
    stdout = on_stdout,
    stderr = function(_, data)
      if data then
        stderr[#stderr + 1] = data
      end
    end,
  }, function(res)
    exited = true
    vim.schedule(function()
      opts.on_exit(res.code, table.concat(stderr))
    end)
  end)
  if not ok then
    return nil, tostring(proc)
  end

  return {
    send = function(msg)
      if not exited then
        pcall(proc.write, proc, vim.json.encode(msg) .. "\n")
      end
    end,
    close_stdin = function()
      if not exited then
        pcall(proc.write, proc, nil)
      end
    end,
    kill = function()
      if exited then
        return
      end
      pcall(proc.kill, proc, "sigterm")
      -- a CLI stuck in something may not listen
      vim.defer_fn(function()
        if not exited then
          pcall(proc.kill, proc, "sigkill")
        end
      end, 1500)
    end,
    alive = function()
      return not exited
    end,
  }
end

return M
