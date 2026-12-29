-- One audit of one plugin: the timeline the UI draws. It folds canonical
-- provider events (see vimmune.provider) into items, and keeps what the audit
-- needs around them: the update, the verdict, phase and token usage.
local uv = vim.uv

---@class vimmune.Item
---@field id string
---@field key string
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
---@field purpose "audit"|"chat"
---@field retried? boolean
---@field state? "completed"|"failed"|"interrupted"
---@field items vimmune.Item[]

---@class vimmune.Thread
---@field id string
---@field name string the plugin
---@field kind "update"|"package" the step between two commits, or everything installed
---@field provider string
---@field model? string
---@field status "queued"|"preparing"|"running"|"idle"|"stopped"|"failed"
---@field phase? string
---@field items vimmune.Item[]
---@field turn? vimmune.Turn the running turn
---@field update? vimmune.Update
---@field commit? string the commit under audit
---@field signals? vimmune.Signal[] pattern scan hits
---@field verdict? vimmune.Verdict
---@field time integer when it was asked for
---@field usage {context?: integer, output: integer}
---@field cost? number
---@field session? vimmune.Session
---@field fence? string the tag its verdict block must carry
---@field stopping? boolean stopped before the reviewer started
---@field ws? string
local Thread = {}
Thread.__index = Thread

local seq = 0

---@return vimmune.Thread
function Thread.new(kind, name, provider)
  seq = seq + 1
  return setmetatable({
    -- sorts by time, and stays unique across Neovims started the same second
    id = ("%s-%s-%d-%d"):format(os.date("%Y%m%d-%H%M%S"), name:gsub("[^%w._-]", "_"), uv.os_getpid(), seq),
    kind = kind,
    name = name,
    provider = provider,
    status = "queued",
    items = {},
    by_id = {},
    usage = { output = 0 },
    spent = { output = 0, cost = 0 }, -- by the sessions before this one
    time = os.time(),
    started = uv.now(),
    listeners = {},
  }, Thread)
end

-- A finished audit read back from history
---@param entry vimmune.Entry
---@param body table
---@return vimmune.Thread
function Thread.restore(entry, body)
  local self = Thread.new(entry.kind, entry.name, entry.provider)
  self.id, self.time = entry.id, entry.time
  self.status = body.status or "idle"
  self.model, self.cost, self.commit = entry.model, entry.cost, entry.to
  self.options = { model = entry.model, effort = entry.effort }
  self.usage = body.usage or self.usage
  self.ws = body.ws
  self.signals = body.signals
  if entry.kind == "update" then
    self.update = {
      name = entry.name,
      from = entry.from,
      to = entry.to,
      commits = body.commits,
      adds = body.adds,
      dels = body.dels,
    }
  end
  if entry.verdict then
    self.verdict = {
      plugin = entry.name,
      verdict = entry.verdict,
      risk = entry.risk,
      summary = entry.summary or "",
      findings = entry.findings or {},
    }
  end
  for _, item in ipairs(body.items or {}) do
    item.started, item.ended = 0, item.elapsed
    item.turn = false
    self:push(item)
  end
  return self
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
  return self.status == "queued" or self.status == "preparing" or self.status == "running"
end

-- Still working towards a verdict, unlike a follow-up question
function Thread:auditing()
  return self:active() and not (self.turn and self.turn.purpose == "chat")
end

---@param item table
---@return vimmune.Item
function Thread:push(item)
  seq = seq + 1
  item.id = item.id or ("vimmune-" .. seq)
  item.key = "item-" .. seq -- ids come from the reviewer and can repeat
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
---@param purpose "audit"|"chat"
---@param title string
---@param text string
---@param extra? table
---@return vimmune.Turn
function Thread:request(purpose, title, text, extra)
  local turn = vim.tbl_extend("force", { purpose = purpose, items = {} }, extra or {})
  self.turn = turn
  -- a follow-up runs in a new session, which may count its ids from the start
  self.by_id = {}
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
    -- a follow-up may run on another model; the verdict keeps its own
    self.model = not self.verdict and ev.model or self.model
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
    self.usage.output = ev.usage.output and self.spent.output + ev.usage.output or self.usage.output
  elseif t == "turn.completed" then
    local turn = self.turn
    self.turn = nil
    self.status = "idle"
    self.cost = ev.cost and self.spent.cost + ev.cost or self.cost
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
    if self.turn then
      return self:apply({ type = "turn.completed", state = "failed", error = "The reviewer exited." })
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

return Thread
