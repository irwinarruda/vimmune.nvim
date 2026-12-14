-- Codex adapter, the same way T3 Code drives Codex: `codex app-server`, a
-- JSON-RPC server on stdio. initialize -> thread/start -> turn/start, then
-- the server streams item and delta notifications.
--
-- The reviewer reads untrusted code, so the thread is locked down: a read-only
-- sandbox (no writes, no network), approvals never asked (anything outside
-- the sandbox is refused), web search off, and no apps, plugins (their MCP
-- servers), memories or hooks.
local Process = require("vimmune.provider.process")

local M = {
  provider = "codex",
  label = "Codex",
}

function M.args(o)
  return {
    o.cmd or "codex",
    "app-server",
    "--disable",
    "apps",
    "--disable",
    "plugins",
    "--disable",
    "memories",
    "--disable",
    "hooks",
  }
end

-- Minimal JSON-RPC client over a vimmune.Process
local function rpc(cmd, opts)
  local seq, pending = 0, {}
  local client = {}
  local proc, err = Process.spawn(cmd, {
    cwd = opts.cwd,
    on_message = function(msg)
      if msg.id ~= nil and msg.method == nil then
        local cb = pending[msg.id]
        pending[msg.id] = nil
        if cb then
          cb(msg.error, msg.result)
        end
      elseif msg.id ~= nil then
        opts.on_request(msg)
      elseif msg.method then
        opts.on_notification(msg.method, msg.params or {})
      end
    end,
    on_exit = function(code, stderr)
      for id, cb in pairs(pending) do
        pending[id] = nil
        cb({ message = "codex app-server exited (" .. code .. ")" })
      end
      opts.on_exit(code, stderr)
    end,
  })
  if not proc then
    return nil, err
  end
  function client.request(method, params, cb)
    seq = seq + 1
    pending[seq] = cb or function() end
    proc.send({ id = seq, method = method, params = params })
  end
  function client.notify(method, params)
    proc.send({ method = method, params = params })
  end
  function client.respond(id, result)
    proc.send({ id = id, result = result })
  end
  function client.fail(id, message)
    proc.send({ id = id, error = { code = -32000, message = message } })
  end
  client.proc = proc
  return client
end

local function handshake(client, cb)
  client.request("initialize", {
    clientInfo = { name = "vimmune", title = "vimmune", version = "0.1.0" },
    capabilities = { experimentalApi = false, requestAttestation = false },
  }, function(err, res)
    if err then
      return cb(err.message)
    end
    client.notify("initialized", nil)
    cb(nil, res)
  end)
end

-- A short-lived app-server for one question: ask(client, init, finish) runs
-- after the handshake, and finish(...) stops the server and passes ... to cb
local function oneshot(o, cb, ask)
  local cmd = o.cmd or "codex"
  if vim.fn.executable(cmd) == 0 then
    return cb(nil, "`" .. cmd .. "` is not on PATH")
  end
  local done, client = false, nil
  local function finish(...)
    if not done then
      done = true
      client.proc.kill()
      cb(...)
    end
  end
  client = rpc(M.args(o), {
    on_request = function(msg)
      client.fail(msg.id, "not supported")
    end,
    on_notification = function() end,
    on_exit = function(code)
      finish(nil, "codex app-server exited (" .. code .. ")")
    end,
  })
  if not client then
    return cb(nil, "could not start codex app-server")
  end
  handshake(client, function(err, init)
    if err then
      return finish(nil, err)
    end
    ask(client, init, finish)
  end)
end

---@param o table provider options
---@param cb fun(health: vimmune.Health)
function M.health(o, cb)
  oneshot(o, function(health, err)
    cb(health or { ok = false, message = err })
  end, function(client, init, finish)
    local version = init and init.userAgent and init.userAgent:match("/(%S+)")
    client.request("account/read", vim.empty_dict(), function(aerr, account)
      local missing = aerr or not (account and account.account)
      finish({
        ok = not missing,
        version = version,
        message = missing and "not logged in (run `codex login`)" or nil,
      })
    end)
  end)
end

-- The models this account can use, from `model/list`
---@param o table provider options
---@param cb fun(models?: vimmune.Model[], err?: string)
function M.models(o, cb)
  oneshot(o, cb, function(client, _, finish)
    client.request("model/list", vim.empty_dict(), function(err, res)
      if err then
        return finish(nil, err.message)
      end
      local models = {}
      for _, m in ipairs(res and res.data or {}) do
        if not m.hidden then
          local efforts = {}
          for _, e in ipairs(m.supportedReasoningEfforts or {}) do
            efforts[#efforts + 1] = e.reasoningEffort
          end
          models[#models + 1] = {
            id = m.id,
            name = m.displayName or m.id,
            description = m.description,
            default = m.isDefault == true,
            efforts = efforts,
            default_effort = m.defaultReasoningEffort,
          }
        end
      end
      finish(models)
    end)
  end)
end

-- "/bin/zsh -lc 'rg -n curl .'" -> "rg -n curl ."
local function short_command(cmd)
  if type(cmd) ~= "string" then
    return nil
  end
  return cmd:match("^%S+ %-lc '(.*)'$") or cmd:match('^%S+ %-lc "(.*)"$') or cmd
end

local function item_info(item)
  local t = item.type
  if t == "agentMessage" then
    return "assistant_message"
  elseif t == "reasoning" then
    return "reasoning"
  elseif t == "commandExecution" then
    return "command_execution", "Shell", short_command(item.command)
  elseif t == "fileChange" then
    return "file_change", "Edit"
  elseif t == "mcpToolCall" then
    return "mcp_tool_call", (item.server or "mcp") .. "." .. (item.tool or "?")
  elseif t == "dynamicToolCall" then
    return "dynamic_tool_call", item.tool
  elseif t == "webSearch" then
    return "web_search", "Search", item.query
  elseif t == "plan" then
    return "plan", "Plan"
  elseif t == "userMessage" or t == "hookPrompt" then
    return nil
  end
  return "unknown", t
end

local DELTAS = {
  ["item/agentMessage/delta"] = "assistant_text",
  ["item/reasoning/textDelta"] = "reasoning_text",
  ["item/reasoning/summaryTextDelta"] = "reasoning_summary_text",
  ["item/commandExecution/outputDelta"] = "command_output",
  ["item/plan/delta"] = "plan_text",
}

---@param input vimmune.SessionInput
---@param emit fun(event: vimmune.Event)
---@return vimmune.Session? session, string? err
function M.start_session(input, emit)
  local o = input.options
  local thread_id, turn_id
  local queue = {} -- turns sent before the thread exists
  local summary_parts = {} -- reasoning item -> summary parts seen
  local stopping = false
  local client

  local function start_turn(text)
    client.request("turn/start", {
      threadId = thread_id,
      input = { { type = "text", text = text, text_elements = {} } },
      effort = o.effort,
      summary = o.summary or "auto",
    }, function(err, res)
      if err then
        emit({ type = "turn.completed", state = "failed", error = err.message })
      elseif res and res.turn then
        turn_id = res.turn.id
      end
    end)
  end

  local function on_notification(method, p)
    if method == "turn/started" then
      turn_id = p.turn and p.turn.id or turn_id
    elseif DELTAS[method] then
      local delta = p.delta or ""
      if method == "item/reasoning/summaryTextDelta" then
        -- a new summary part starts a new paragraph
        local seen = summary_parts[p.itemId] or {}
        summary_parts[p.itemId] = seen
        if not seen[p.summaryIndex or 0] then
          if next(seen) then
            delta = "\n\n" .. delta
          end
          seen[p.summaryIndex or 0] = true
        end
      end
      emit({ type = "content.delta", item_id = p.itemId, stream_kind = DELTAS[method], delta = delta })
    elseif method == "item/started" and p.item then
      local item_type, title, detail = item_info(p.item)
      if item_type then
        emit({ type = "item.started", item_id = p.item.id, item_type = item_type, title = title, detail = detail })
      end
    elseif method == "item/completed" and p.item then
      local item = p.item
      local item_type = item_info(item)
      if item_type then
        local failed = item.status == "failed" or item.status == "declined" or (item.exitCode and item.exitCode ~= 0)
        emit({
          type = "item.completed",
          item_id = item.id,
          status = failed and "failed" or "completed",
          output = type(item.aggregatedOutput) == "string" and item.aggregatedOutput or nil,
          -- the final text wins over the streamed deltas
          text = item_type == "assistant_message" and item.text or nil,
        })
      end
    elseif method == "thread/tokenUsage/updated" and p.tokenUsage then
      local total, last = p.tokenUsage.total or {}, p.tokenUsage.last or {}
      emit({
        type = "thread.token-usage.updated",
        usage = { context = last.inputTokens, output = total.outputTokens },
      })
    elseif method == "turn/completed" and p.turn then
      local status = p.turn.status
      emit({
        type = "turn.completed",
        turn_id = p.turn.id,
        state = status == "completed" and "completed" or status == "interrupted" and "interrupted" or "failed",
        error = type(p.turn.error) == "table" and p.turn.error.message or nil,
      })
      turn_id = nil
    elseif method == "error" and p.error then
      emit({ type = p.willRetry and "runtime.warning" or "runtime.error", message = p.error.message })
    elseif method == "warning" or method == "configWarning" or method == "deprecationNotice" then
      emit({ type = "runtime.warning", message = p.message or p.summary or method })
    end
  end

  local err
  client, err = rpc(M.args(o), {
    cwd = input.cwd,
    on_notification = on_notification,
    on_request = function(msg)
      -- approvals never ask, so a request here is unexpected: refuse it
      local m = msg.method or ""
      if m:match("requestApproval$") then
        client.respond(msg.id, { decision = "decline" })
      else
        client.fail(msg.id, "vimmune reviewers cannot do that")
      end
    end,
    on_exit = function(code, stderr)
      if turn_id or #queue > 0 then
        emit({
          type = "turn.completed",
          state = stopping and "interrupted" or "failed",
          error = not stopping and ("codex exited with code " .. code .. "\n" .. vim.trim(stderr)) or nil,
        })
      end
      emit({ type = "session.exited", code = code, stderr = stderr })
    end,
  })
  if not client then
    return nil, err
  end

  local function fail(message)
    emit({ type = "runtime.error", message = message })
    if #queue > 0 then
      queue = {}
      emit({ type = "turn.completed", state = "failed", error = message })
    end
  end

  local function open_thread(model)
    client.request("thread/start", {
      model = model,
      cwd = input.cwd,
      sandbox = "read-only",
      approvalPolicy = "never",
      ephemeral = true,
      developerInstructions = input.instructions,
      config = { web_search = "disabled" },
    }, function(terr, res)
      if terr then
        return fail(terr.message)
      end
      thread_id = res.thread.id
      emit({ type = "session.started", model = res.model or model })
      for _, text in ipairs(queue) do
        start_turn(text)
      end
      queue = {}
    end)
  end

  handshake(client, function(herr)
    if herr then
      return fail(herr)
    end
    if o.model then
      return open_thread(o.model)
    end
    -- The model in config.toml may not be available to this account, so ask
    -- the server for the account's default instead
    client.request("model/list", vim.empty_dict(), function(merr, res)
      local model
      for _, m in ipairs((not merr and res and res.data) or {}) do
        if m.isDefault then
          model = m.id
        end
      end
      open_thread(model)
    end)
  end)

  local seq = 0
  ---@type vimmune.Session
  return {
    send_turn = function(text)
      seq = seq + 1
      emit({ type = "turn.started", turn_id = "turn-" .. seq })
      if thread_id then
        start_turn(text)
      else
        queue[#queue + 1] = text
      end
    end,
    interrupt_turn = function()
      if thread_id and turn_id then
        client.request("turn/interrupt", { threadId = thread_id, turnId = turn_id })
      end
    end,
    stop_session = function()
      stopping = true
      client.proc.close_stdin()
      client.proc.kill()
    end,
  }
end

return M
