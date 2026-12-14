-- Claude Code adapter. T3 Code drives Claude through the Agent SDK, which
-- runs the `claude` CLI in stream-json mode; Lua can't use the SDK, so this
-- speaks that stream-json protocol to the CLI directly.
--
-- The reviewer reads untrusted code, so the session is locked down:
-- --restricted drops every tool that runs commands or touches the network and
-- confines file tools to the workspace, --safe-mode skips CLAUDE.md, hooks and
-- plugins, --strict-mcp-config loads no MCP servers, and only Read, Grep and
-- Glob exist.
local Process = require("vimmune.provider.process")

local M = {
  provider = "claude",
  label = "Claude Code",
}

---@param input vimmune.SessionInput
function M.args(input)
  local o = input.options
  local args = {
    o.cmd or "claude",
    "-p",
    "--input-format",
    "stream-json",
    "--output-format",
    "stream-json",
    "--verbose",
    "--include-partial-messages",
    "--restricted",
    "--safe-mode",
    "--strict-mcp-config",
    "--tools",
    "Read,Grep,Glob",
    "--allowedTools",
    "Read,Grep,Glob",
    "--permission-mode",
    "dontAsk",
    "--permission-prompts",
    "none",
    "--no-session-persistence",
    -- thinking arrives as readable summaries, the same setup T3 Code uses
    "--thinking-display",
    "summarized",
    "--settings",
    vim.json.encode({ alwaysThinkingEnabled = true, showThinkingSummaries = true }),
    "--append-system-prompt",
    input.instructions,
  }
  if o.model then
    vim.list_extend(args, { "--model", o.model })
  end
  if o.effort then
    vim.list_extend(args, { "--effort", o.effort })
  end
  if input.read_dirs and #input.read_dirs > 0 then
    args[#args + 1] = "--add-dir"
    vim.list_extend(args, input.read_dirs)
  end
  return args
end

---@param o table provider options
---@param cb fun(health: vimmune.Health)
function M.health(o, cb)
  local cmd = o.cmd or "claude"
  if vim.fn.executable(cmd) == 0 then
    return cb({ ok = false, message = "`" .. cmd .. "` is not on PATH" })
  end
  vim.system({ cmd, "--version" }, { text = true }, function(v)
    vim.system({ cmd, "auth", "status", "--json" }, { text = true }, function(a)
      vim.schedule(function()
        local version = vim.trim(v.stdout or ""):match("^(%S+)")
        local ok, status = pcall(vim.json.decode, a.stdout or "")
        local logged_in = ok and type(status) == "table" and status.loggedIn == true
        cb({
          ok = v.code == 0 and logged_in,
          version = version,
          message = not logged_in and "not logged in (run `claude auth login`)" or nil,
        })
      end)
    end)
  end)
end

-- The account's models, from the same `initialize` control request the Agent
-- SDK sends. No turn starts, so it costs nothing.
---@param o table provider options
---@param cb fun(models?: vimmune.Model[], err?: string)
function M.models(o, cb)
  local cmd = o.cmd or "claude"
  if vim.fn.executable(cmd) == 0 then
    return cb(nil, "`" .. cmd .. "` is not on PATH")
  end
  local done, proc, err = false, nil, nil
  local function finish(models, message)
    if not done then
      done = true
      if proc then
        proc.kill()
      end
      cb(models, message)
    end
  end
  proc, err = Process.spawn({
    cmd,
    "-p",
    "--input-format",
    "stream-json",
    "--output-format",
    "stream-json",
    "--verbose",
    "--safe-mode",
    "--strict-mcp-config",
    "--no-session-persistence",
  }, {
    cwd = vim.fn.stdpath("cache"),
    on_message = function(msg)
      local res = msg.type == "control_response" and msg.response
      if not res or res.request_id ~= "models" then
        return
      end
      if res.subtype == "error" then
        return finish(nil, tostring(res.error))
      end
      local models = {}
      for _, m in ipairs(res.response and res.response.models or {}) do
        models[#models + 1] = {
          -- "default" follows Claude Code's own default, same as no --model
          id = m.value ~= "default" and m.value or nil,
          name = m.displayName or m.value,
          description = m.description,
          default = m.value == "default",
          efforts = m.supportedEffortLevels or {},
        }
      end
      finish(models)
    end,
    on_exit = function(code, stderr)
      finish(nil, ("claude exited (%d) %s"):format(code, vim.trim(stderr)))
    end,
  })
  if not proc then
    return cb(nil, err)
  end
  proc.send({ type = "control_request", request_id = "models", request = { subtype = "initialize" } })
  vim.defer_fn(function()
    finish(nil, "claude did not list its models in time")
  end, 20000)
end

local function tool_detail(name, args)
  if type(args) ~= "table" then
    return nil
  end
  if name == "Read" then
    return args.file_path
  elseif name == "Grep" then
    local where = args.path or args.glob
    return ("%q"):format(args.pattern or "") .. (where and (" in " .. where) or "")
  elseif name == "Glob" then
    return (args.pattern or "") .. (args.path and (" in " .. args.path) or "")
  end
  return vim.json.encode(args)
end

local function result_text(content)
  if type(content) == "string" then
    return content
  end
  local parts = {}
  for _, c in ipairs(content or {}) do
    if c.type == "text" then
      parts[#parts + 1] = c.text
    end
  end
  return table.concat(parts, "\n")
end

---@param input vimmune.SessionInput
---@param emit fun(event: vimmune.Event)
---@return vimmune.Session? session, string? err
function M.start_session(input, emit)
  local turn_seq, turn_id = 0, nil
  local message_id = "msg"
  local blocks = {} -- content block index -> {id, kind, json}
  local tools = {} -- tool_use id -> name
  local done_output = 0 -- output tokens of finished turns
  local live_output = 0 -- output tokens of finished messages in this turn
  local req_seq = 0
  local stopping = false

  -- context: tokens the latest request sent; output: generated in the whole thread
  local function usage_event(context)
    emit({
      type = "thread.token-usage.updated",
      usage = { context = context, output = done_output + live_output },
    })
  end

  local function on_stream_event(ev)
    local t = ev.type
    if t == "message_start" then
      message_id = ev.message and ev.message.id or (message_id .. "+")
      blocks = {}
      local u = ev.message and ev.message.usage
      if u then
        usage_event((u.input_tokens or 0) + (u.cache_read_input_tokens or 0) + (u.cache_creation_input_tokens or 0))
      end
    elseif t == "content_block_start" then
      local cb = ev.content_block or {}
      local id = message_id .. ":" .. ev.index
      if cb.type == "thinking" or cb.type == "redacted_thinking" then
        blocks[ev.index] = { id = id, kind = "reasoning" }
        emit({ type = "item.started", item_id = id, item_type = "reasoning" })
        if cb.type == "redacted_thinking" then
          emit({ type = "content.delta", item_id = id, stream_kind = "reasoning_summary_text", delta = "(redacted)" })
        end
      elseif cb.type == "text" then
        blocks[ev.index] = { id = id, kind = "assistant" }
        emit({ type = "item.started", item_id = id, item_type = "assistant_message" })
      elseif cb.type == "tool_use" then
        blocks[ev.index] = { id = cb.id, kind = "tool", json = {} }
        tools[cb.id] = cb.name
        emit({ type = "item.started", item_id = cb.id, item_type = "dynamic_tool_call", title = cb.name })
      end
    elseif t == "content_block_delta" then
      local b, d = blocks[ev.index], ev.delta or {}
      if not b then
        return
      end
      if d.type == "thinking_delta" and d.thinking ~= "" then
        -- Claude returns summarized thinking, never raw chain of thought
        emit({ type = "content.delta", item_id = b.id, stream_kind = "reasoning_summary_text", delta = d.thinking })
      elseif d.type == "text_delta" then
        emit({ type = "content.delta", item_id = b.id, stream_kind = "assistant_text", delta = d.text })
      elseif d.type == "input_json_delta" then
        b.json[#b.json + 1] = d.partial_json
      end
    elseif t == "content_block_stop" then
      local b = blocks[ev.index]
      if not b then
        return
      end
      if b.kind == "tool" then
        local ok, args = pcall(vim.json.decode, table.concat(b.json))
        emit({ type = "item.updated", item_id = b.id, detail = tool_detail(tools[b.id], ok and args or nil) })
      else
        emit({ type = "item.completed", item_id = b.id, status = "completed" })
      end
    elseif t == "message_delta" and ev.usage then
      live_output = live_output + (ev.usage.output_tokens or 0)
      usage_event(nil)
    end
  end

  local function on_message(msg)
    local t = msg.type
    if t == "system" and msg.subtype == "init" then
      emit({ type = "session.started", model = msg.model })
    elseif t == "stream_event" and msg.event and not msg.parent_tool_use_id then
      on_stream_event(msg.event)
    elseif t == "user" and msg.message and type(msg.message.content) == "table" then
      for _, c in ipairs(msg.message.content) do
        if c.type == "tool_result" then
          emit({
            type = "item.completed",
            item_id = c.tool_use_id,
            status = c.is_error and "failed" or "completed",
            output = result_text(c.content),
          })
        end
      end
    elseif t == "result" then
      done_output = done_output + (msg.usage and msg.usage.output_tokens or live_output)
      live_output = 0
      usage_event(nil)
      local interrupted = msg.terminal_reason == "aborted_tools" or msg.terminal_reason == "aborted_streaming"
      local ok = msg.subtype == "success" and not msg.is_error
      emit({
        type = "turn.completed",
        turn_id = turn_id,
        state = interrupted and "interrupted" or ok and "completed" or "failed",
        error = not ok and (type(msg.result) == "string" and msg.result or msg.subtype) or nil,
        cost = msg.total_cost_usd,
      })
      turn_id = nil
    end
  end

  local proc, err = Process.spawn(M.args(input), {
    cwd = input.cwd,
    on_message = on_message,
    on_exit = function(code, stderr)
      if turn_id then
        emit({
          type = "turn.completed",
          turn_id = turn_id,
          state = stopping and "interrupted" or "failed",
          error = not stopping and ("claude exited with code " .. code .. "\n" .. vim.trim(stderr)) or nil,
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
      proc.send({ type = "user", message = { role = "user", content = text }, parent_tool_use_id = vim.NIL })
      return turn_id
    end,
    interrupt_turn = function()
      req_seq = req_seq + 1
      proc.send({ type = "control_request", request_id = "vimmune-" .. req_seq, request = { subtype = "interrupt" } })
    end,
    stop_session = function()
      stopping = true
      proc.close_stdin()
      proc.kill()
    end,
  }
end

return M
