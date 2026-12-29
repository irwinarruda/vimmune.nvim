-- Antigravity adapter: the `agy` CLI in stream-json mode, on the login it
-- keeps in its own dot files (`agy login`). T3 Code gives agy a private config
-- folder, which is why it needs a second sign-in there; this doesn't.
--
-- The reviewer reads untrusted code, so the session is locked down twice:
--   * it runs as a custom agent, written into the review workspace, whose only
--     file tool is read_file: no shell, no writes, no web, no subagents
--   * deny rules cover the same actions, and deny wins over every other rule
-- Reads are allowed in the workspace and the plugin. agy also lets any session
-- read the temp folder. It refuses the rest and ends the turn, which vimmune
-- treats as no verdict. The plugin's folder is a read rule and never a
-- workspace (--add-dir): agy runs the hooks it finds in a workspace.
local Process = require("vimmune.provider.process")

local M = {
  provider = "agy",
  label = "Antigravity",
  icon = "Λ",
  hl = "VimmuneAgy",
}

local EFFORTS = { "none", "minimal", "low", "medium", "high", "xhigh", "max" }

-- Rules match real paths, and stdpath folders are often symlinks
local function read_rule(path)
  return ("read_file(%s)"):format(vim.uv.fs_realpath(path) or path)
end

---@param input vimmune.SessionInput
function M.settings(input)
  local allow = { read_rule(input.cwd) }
  for _, dir in ipairs(input.read_dirs or {}) do
    allow[#allow + 1] = read_rule(dir)
  end
  return {
    toolPermission = "request-review",
    agentMode = "", -- "auto" would let a model approve reads outside the rules
    permissions = {
      allow = allow,
      deny = { "command(*)", "unsandboxed(*)", "write_file(*)", "read_url(*)", "execute_url(*)", "mcp(*)" },
    },
  }
end

---@param instructions string
function M.agent(instructions)
  return table.concat({
    "---",
    "name: vimmune",
    "description: Read-only security reviewer",
    "mainAgent: true",
    "subagent: false",
    "excludeDefaultComponents: true",
    "tools:",
    "  - read_file",
    "---",
    instructions,
    "",
    "Your only tool is read_file. It needs absolute paths and it cannot list folders, so work from the file lists you are given.",
  }, "\n")
end

---@param input vimmune.SessionInput
function M.args(input)
  local o = input.options
  local args = {
    o.cmd or "agy",
    "--input-format",
    "stream-json",
    "--output-format",
    "stream-json",
    "--sandbox",
    "--disable-slash-commands",
    "--agent",
    "vimmune",
    "--settings",
    vim.json.encode(M.settings(input)),
  }
  if o.model then
    vim.list_extend(args, { "--model", o.model })
  end
  if o.effort then
    vim.list_extend(args, { "--effort", o.effort })
  end
  return args
end

---@param o table provider options
---@param cb fun(health: vimmune.Health)
function M.health(o, cb)
  local cmd = o.cmd or "agy"
  if vim.fn.executable(cmd) == 0 then
    return cb({ ok = false, message = "`" .. cmd .. "` is not on PATH" })
  end
  vim.system({ cmd, "--version" }, { text = true }, function(v)
    vim.system({ cmd, "login", "--status" }, { text = true }, function(s)
      vim.schedule(function()
        cb({
          ok = v.code == 0 and s.code == 0,
          version = vim.trim(v.stdout or ""):match("^(%S+)"),
          message = s.code ~= 0 and "not logged in (run `agy login`)" or nil,
        })
      end)
    end)
  end)
end

-- `agy models` prints one line per model and effort:
--   gemini-4-neon-high<TAB>Gemini Neon (High)
---@param out string
---@return vimmune.Model[]
function M.parse_models(out)
  local models = {
    { id = nil, name = "Default", description = "The model saved in agy", default = true, efforts = {} },
  }
  local by_id = {}
  for line in out:gmatch("[^\n]+") do
    local id, name = line:match("^(%S+)\t(.+)$")
    if id then
      local base, effort = id:match("^(.+)%-(%l+)$")
      if not vim.tbl_contains(EFFORTS, effort) then
        base, effort = id, nil
      end
      local model = by_id[base]
      if not model then
        model = { id = base, name = effort and name:gsub("%s*%b()%s*$", "") or name, default = false, efforts = {} }
        by_id[base] = model
        models[#models + 1] = model
      end
      model.efforts[#model.efforts + 1] = effort
    end
  end
  for _, model in ipairs(models) do
    table.sort(model.efforts, function(a, b)
      return vim.fn.index(EFFORTS, a) < vim.fn.index(EFFORTS, b)
    end)
  end
  return models
end

---@param o table provider options
---@param cb fun(models?: vimmune.Model[], err?: string)
function M.models(o, cb)
  local cmd = o.cmd or "agy"
  if vim.fn.executable(cmd) == 0 then
    return cb(nil, "`" .. cmd .. "` is not on PATH")
  end
  vim.system({ cmd, "models" }, { text = true, timeout = 20000 }, function(res)
    vim.schedule(function()
      local models = M.parse_models(res.stdout or "")
      if res.code ~= 0 or #models == 1 then
        local err = vim.trim(res.stderr or ""):match("[^\n]*$")
        return cb(nil, err ~= "" and err or "agy listed no models (run `agy login`)")
      end
      cb(models)
    end)
  end)
end

local TITLES = { read_file = "Read" }

---@param input vimmune.SessionInput
---@param emit fun(event: vimmune.Event)
---@return vimmune.Session? session, string? err
function M.start_session(input, emit)
  local agents = input.cwd .. "/.agents/agents"
  vim.fn.mkdir(agents, "p")
  vim.fn.writefile(vim.split(M.agent(input.instructions), "\n", { plain = true }), agents .. "/vimmune.md")

  local turn_seq, turn_id = 0, nil
  local stopping = false
  local texts = {} -- replies being streamed

  local function on_step(s)
    local id = "agy-" .. tostring(s.step_index)
    if s.step_type == "tool" then
      local info = s.tool_info or {}
      if s.state == "ACTIVE" then
        local name = info.name or s.tool_name or "tool"
        local params = info.parameters or {}
        emit({
          type = "item.started",
          item_id = id,
          item_type = "dynamic_tool_call",
          title = TITLES[name] or name,
          detail = params.Path or (next(params) and vim.json.encode(params)) or nil,
        })
      elseif s.state == "DONE" then
        local err = info.error
        emit({
          type = "item.completed",
          item_id = id,
          status = err and "failed" or "completed",
          output = err and tostring(type(err) == "table" and err.message or err)
            or (type(info.output) == "string" and info.output or nil),
        })
      end
    elseif s.step_type == "agent_response" then
      if s.text_delta and s.text_delta ~= "" then
        if not texts[id] then
          texts[id] = true
          emit({ type = "item.started", item_id = id, item_type = "assistant_message" })
        end
        emit({ type = "content.delta", item_id = id, stream_kind = "assistant_text", delta = s.text_delta })
      end
      if s.state == "DONE" and texts[id] then
        texts[id] = nil
        emit({ type = "item.completed", item_id = id, status = "completed" })
      end
    end
  end

  local function on_result(r)
    local u = r.usage or {}
    emit({
      type = "thread.token-usage.updated",
      usage = { context = (u.input_tokens or 0) + (u.cache_read_tokens or 0), output = u.output_tokens },
    })
    if r.denied_actions and #r.denied_actions > 0 then
      emit({ type = "runtime.warning", message = "agy refused to read a file outside the review workspace and the plugin." })
    end
    local ok = r.status == "SUCCESS"
    if turn_id then
      -- before the event: whoever hears it may start the next turn right there
      local id = turn_id
      turn_id = nil
      emit({
        type = "turn.completed",
        turn_id = id,
        state = ok and "completed" or stopping and "interrupted" or "failed",
        error = not ok and not stopping and tostring(r.error or r.status) or nil,
      })
    end
  end

  local proc, err = Process.spawn(M.args(input), {
    cwd = input.cwd,
    on_message = function(msg)
      if msg.event == "init" then
        emit({ type = "session.started", model = msg.init and msg.init.model })
      elseif msg.event == "step_update" and msg.step_update then
        on_step(msg.step_update)
      elseif msg.event == "result" and msg.result then
        on_result(msg.result)
      end
    end,
    on_exit = function(code, stderr)
      if turn_id then
        emit({
          type = "turn.completed",
          turn_id = turn_id,
          state = stopping and "interrupted" or "failed",
          error = not stopping and ("agy exited with code " .. code .. "\n" .. vim.trim(stderr)) or nil,
        })
        turn_id = nil
      end
      emit({ type = "session.exited", code = code, stderr = stderr })
    end,
  })
  if not proc then
    return nil, err
  end

  ---@type vimmune.Session
  return {
    send_turn = function(text)
      turn_seq = turn_seq + 1
      turn_id = "turn-" .. turn_seq
      emit({ type = "turn.started", turn_id = turn_id })
      proc.send({ event = "user", message = { content = text } })
      return turn_id
    end,
    stop_session = function()
      stopping = true
      proc.close_stdin()
      proc.kill()
    end,
  }
end

return M
