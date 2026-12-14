-- A review thread: the timeline the UI draws. It folds canonical provider
-- events (see vimmune.provider) into items, and keeps what the review needs
-- around them: the updates under review, verdicts, phase and token usage.
local uv = vim.uv

---@class vimmune.Item
---@field id string
---@field kind "request"|"reasoning"|"message"|"tool"|"notice"
---@field title? string
---@field detail? string
---@field text string
---@field output? string
---@field status "running"|"completed"|"failed"
---@field level? "info"|"ok"|"warn"|"error"
---@field started integer
---@field ended? integer
---@field turn? vimmune.Turn
---@field open? boolean nil follows the defaults, true/false once toggled

---@class vimmune.Turn
---@field purpose "audit"|"scan"|"chat"
---@field target? string plugin of a deep scan
---@field retried? boolean
---@field state? "completed"|"failed"|"interrupted"
---@field items vimmune.Item[]

---@class vimmune.Thread
---@field kind "audit"|"scan"
---@field provider string
---@field model? string
---@field status "preparing"|"running"|"idle"|"stopped"|"failed"
---@field phase? string
---@field items vimmune.Item[]
---@field turn? vimmune.Turn the running turn
---@field updates vimmune.Update[]
---@field verdicts table<string, vimmune.Verdict>
---@field scans table<string, vimmune.Verdict>
---@field state table<string, string> per-plugin state for the UI
---@field usage {context?: integer, output: integer}
---@field cost? number
---@field session? vimmune.Session
---@field ws? string
local Thread = {}
Thread.__index = Thread

local seq = 0

---@return vimmune.Thread
function Thread.new(kind, provider)
  return setmetatable({
    kind = kind,
    provider = provider,
    status = "preparing",
    items = {},
    by_id = {},
    updates = {},
    verdicts = {},
    scans = {},
    state = {},
    usage = { output = 0 },
    started = uv.now(),
    listeners = {},
  }, Thread)
end

function Thread:on_change(fn)
  self.listeners[#self.listeners + 1] = fn
end

function Thread:changed()
  for _, fn in ipairs(self.listeners) do
    fn(self)
  end
end

function Thread:active()
  return self.status == "preparing" or self.status == "running"
end

---@param item table
---@return vimmune.Item
function Thread:push(item)
  seq = seq + 1
  item.id = item.id or ("vimmune-" .. seq)
  item.text = item.text or ""
  item.started = item.started or uv.now()
  item.status = item.status or "completed"
  if item.turn == nil then
    item.turn = self.turn
  end
  self.items[#self.items + 1] = item
  self.by_id[item.id] = item
  if item.turn then
    table.insert(item.turn.items, item)
  end
  return item
end

---@param level? "info"|"ok"|"warn"|"error"
function Thread:notice(text, level)
  self:push({ kind = "notice", text = text, level = level or "info", turn = false })
  self:changed()
end

function Thread:set_phase(phase, status)
  self.phase = phase
  if status then
    self.status = status
  end
  self:changed()
end

-- Opens a turn and records what was sent, before the provider answers
---@param purpose "audit"|"scan"|"chat"
---@param title string
---@param text string
---@param extra? table
---@return vimmune.Turn
function Thread:request(purpose, title, text, extra)
  local turn = vim.tbl_extend("force", { purpose = purpose, items = {} }, extra or {})
  self.turn = turn
  self.status = "running"
  self.turn_started = uv.now()
  self:push({ kind = "request", title = title, text = text, turn = turn })
  self:changed()
  return turn
end

local KIND = { reasoning = "reasoning", plan = "reasoning", assistant_message = "message" }

function Thread:ensure(id, item_type)
  local item = self.by_id[id]
  if not item then
    item = self:push({ id = id, kind = KIND[item_type] or "tool", status = "running", output = "" })
  end
  return item
end

---@param ev vimmune.Event
function Thread:apply(ev)
  local t = ev.type
  if t == "session.started" then
    self.model = ev.model or self.model
  elseif t == "item.started" then
    local item = self:ensure(ev.item_id, ev.item_type)
    item.title = ev.title or item.title or (ev.item_type == "plan" and "Plan" or nil)
    item.detail = ev.detail or item.detail
  elseif t == "item.updated" then
    local item = self:ensure(ev.item_id, "unknown")
    item.title = ev.title or item.title
    item.detail = ev.detail or item.detail
  elseif t == "content.delta" then
    local kind = ev.stream_kind
    local item = self:ensure(ev.item_id, kind == "assistant_text" and "assistant_message" or kind == "command_output" and "unknown" or "reasoning")
    if kind == "command_output" then
      item.output = (item.output or "") .. ev.delta
    else
      item.text = item.text .. ev.delta
    end
  elseif t == "item.completed" then
    local item = self.by_id[ev.item_id]
    if item then
      item.status = ev.status == "failed" and "failed" or "completed"
      item.ended = uv.now()
      if ev.output and ev.output ~= "" then
        item.output = ev.output
      end
      if ev.text and ev.text ~= "" then
        item.text = ev.text
      end
    end
  elseif t == "thread.token-usage.updated" then
    self.usage.context = ev.usage.context or self.usage.context
    self.usage.output = ev.usage.output or self.usage.output
  elseif t == "turn.completed" then
    local turn = self.turn
    self.turn = nil
    self.status = "idle"
    self.cost = ev.cost or self.cost
    for _, item in ipairs(self.items) do
      if item.status == "running" and item.kind ~= "notice" then
        item.status = ev.state == "completed" and "completed" or "failed"
        item.ended = uv.now()
      end
    end
    if turn then
      turn.state = ev.state
      if ev.state == "failed" and ev.error then
        self:notice(vim.trim(ev.error), "error")
      elseif ev.state == "interrupted" then
        self:notice("Stopped.", "warn")
      end
      if self.on_turn_completed then
        self.on_turn_completed(turn)
      end
    end
  elseif t == "runtime.warning" then
    self:notice(ev.message, "warn")
  elseif t == "runtime.error" then
    self:notice(ev.message, "error")
  elseif t == "session.exited" then
    self.session = nil
    if self.status == "running" then
      self.status = "failed"
    end
  end
  self:changed()
end

-- Everything the assistant wrote in a turn, in order
---@param turn vimmune.Turn
function Thread:turn_text(turn)
  local parts = {}
  for _, item in ipairs(turn.items) do
    if item.kind == "message" then
      parts[#parts + 1] = item.text
    end
  end
  return table.concat(parts, "\n\n")
end

---@return vimmune.Update?
function Thread:update(name)
  for _, u in ipairs(self.updates) do
    if u.name == name then
      return u
    end
  end
end

return Thread
