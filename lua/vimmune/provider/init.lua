-- Provider service, modeled on T3 Code's provider layer: each provider is an
-- adapter with the same small contract, every adapter translates its native
-- stream into one set of canonical events, and the rest of vimmune (thread,
-- UI, review) only ever sees those events. Adding a provider means adding an
-- adapter to the registry below.
--
-- Adapter contract:
--   provider        string id ("claude", "codex")
--   label           display name
--   health(opts, cb)                    cb(vimmune.Health)
--   models(opts, cb)                    cb(vimmune.Model[]?, err?), live from the CLI
--   start_session(input, emit)          -> vimmune.Session | nil, err
--
-- Session:
--   send_turn(text)   starts a turn; results only arrive as events
--   interrupt_turn()  stops the running turn, keeps the session
--   stop_session()    ends the process
--
-- Canonical events (emit):
--   session.started            {model}
--   session.exited             {code, stderr}
--   turn.started               {turn_id}
--   turn.completed             {turn_id, state = "completed"|"failed"|"interrupted", error?, cost?}
--   item.started               {item_id, item_type, title?, detail?}
--   item.updated               {item_id, title?, detail?}
--   item.completed             {item_id, status = "completed"|"failed", output?, text?}
--   content.delta              {item_id, stream_kind, delta}
--   thread.token-usage.updated {usage = {context?, output?}}
--   runtime.warning            {message}
--   runtime.error              {message}
--
-- item_type: assistant_message, reasoning, command_execution, dynamic_tool_call,
--   mcp_tool_call, file_change, web_search, plan, unknown
-- stream_kind: assistant_text, reasoning_text, reasoning_summary_text,
--   command_output, plan_text

---@class vimmune.Health
---@field ok boolean
---@field version? string
---@field message? string

---@class vimmune.Model
---@field id? string passed to the CLI; nil means the provider's default
---@field name string
---@field description? string
---@field default boolean the model used when none is chosen
---@field efforts string[] effort levels it accepts, empty when it has none
---@field default_effort? string

---@class vimmune.SessionInput
---@field cwd string
---@field instructions string system-level instructions for the reviewer
---@field read_dirs? string[] extra directories the reviewer may read
---@field options table provider options from the config

---@class vimmune.Session
---@field send_turn fun(text: string)
---@field interrupt_turn fun()
---@field stop_session fun()

---@alias vimmune.Event table

local M = {}

M.adapters = {
  claude = require("vimmune.provider.claude"),
  codex = require("vimmune.provider.codex"),
}

---@return string[]
function M.list()
  local ids = vim.tbl_keys(M.adapters)
  table.sort(ids)
  return ids
end

function M.get(id)
  return M.adapters[id]
end

function M.options(id)
  return require("vimmune.config").options.providers[id] or {}
end

---@param id string
---@param cb fun(health: vimmune.Health)
function M.health(id, cb)
  local adapter = M.adapters[id]
  if not adapter then
    return cb({ ok = false, message = "unknown provider " .. tostring(id) })
  end
  adapter.health(M.options(id), cb)
end

local cache = {} -- provider id -> vimmune.Model[]

---@param id string
---@param cb fun(models?: vimmune.Model[], err?: string)
function M.models(id, cb)
  local adapter = M.adapters[id]
  if not adapter then
    return cb(nil, "unknown provider " .. tostring(id))
  end
  if cache[id] then
    return cb(cache[id])
  end
  adapter.models(M.options(id), function(models, err)
    cache[id] = models
    cb(models, err)
  end)
end

-- Every provider's models, asked in parallel
---@param cb fun(catalog: table<string, vimmune.Model[]>, errors: table<string, string>)
function M.catalog(cb)
  local ids = M.list()
  local catalog, errors, left = {}, {}, #ids
  for _, id in ipairs(ids) do
    M.models(id, function(models, err)
      catalog[id], errors[id] = models, (not models) and (err or "no models") or nil
      left = left - 1
      if left == 0 then
        cb(catalog, errors)
      end
    end)
  end
end

-- Starts a session on one provider; every event it emits is tagged with the
-- provider id before it reaches on_event
---@param id string
---@param input {cwd: string, instructions: string, read_dirs?: string[], options?: table}
---@param on_event fun(event: vimmune.Event)
---@return vimmune.Session? session, string? err
function M.start_session(id, input, on_event)
  local adapter = M.adapters[id]
  if not adapter then
    return nil, "unknown provider " .. tostring(id)
  end
  input = vim.tbl_extend("force", { options = M.options(id) }, input)
  return adapter.start_session(input, function(event)
    event.provider = id
    on_event(event)
  end)
end

return M
