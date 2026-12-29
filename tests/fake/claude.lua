-- Fake Claude Code: answers each stream-json user message with a scripted
-- turn (thinking, a Read tool call, a reply with a verdict block)
local function out(t)
  io.write(vim.json.encode(t), "\n")
  io.flush()
end
local function ev(e)
  out({ type = "stream_event", event = e, parent_tool_use_id = vim.NIL })
end
-- echo the args so tests can check the sandbox flags
local args = table.concat(arg, "\31")
out({ type = "system", subtype = "init", model = "claude-test-1", tools = { "Read" }, args = args })
-- FAKE_DELAY (ms) leaves time to look at a running audit
local delay = tonumber(vim.env.FAKE_DELAY)
-- FAKE_FORGET: the first reply has no verdict, and the second takes its time
local forget = vim.env.FAKE_FORGET
local turn = 0
for line in io.lines() do
  local msg = vim.json.decode(line)
  if msg.type == "control_request" and msg.request.subtype == "initialize" then
    local efforts = { "low", "high", "max" }
    out({
      type = "control_response",
      response = {
        subtype = "success",
        request_id = msg.request_id,
        response = {
          models = {
            { value = "default", displayName = "Default (recommended)", description = "Big", supportedEffortLevels = efforts },
            { value = "small", displayName = "Small", description = "Quick", supportedEffortLevels = efforts },
            { value = "old", displayName = "Old", description = "No effort levels" },
          },
        },
      },
    })
  elseif msg.type == "user" then
    turn = turn + 1
    local text = msg.message.content
    local names = {}
    for name in text:gmatch("\n## (%S+)") do
      names[#names + 1] = name
    end
    local id = "msg_" .. turn
    ev({ type = "message_start", message = { id = id, usage = { input_tokens = 100, cache_read_input_tokens = 900 } } })
    ev({ type = "content_block_start", index = 0, content_block = { type = "thinking", thinking = "" } })
    ev({ type = "content_block_delta", index = 0, delta = { type = "thinking_delta", thinking = "Looking at the diff " } })
    ev({ type = "content_block_delta", index = 0, delta = { type = "thinking_delta", thinking = "first." } })
    ev({ type = "content_block_stop", index = 0 })
    ev({ type = "content_block_start", index = 1, content_block = { type = "tool_use", id = "toolu_" .. turn, name = "Read" } })
    ev({ type = "content_block_delta", index = 1, delta = { type = "input_json_delta", partial_json = '{"file_path": "/ws/a/update' } })
    ev({ type = "content_block_delta", index = 1, delta = { type = "input_json_delta", partial_json = '.diff"}' } })
    ev({ type = "content_block_stop", index = 1 })
    ev({ type = "message_delta", usage = { output_tokens = 40 } })
    out({ type = "user", message = { role = "user", content = { { type = "tool_result", tool_use_id = "toolu_" .. turn, content = "1\t+evil()" } } } })
    if forget and turn == 2 then
      vim.uv.sleep(3000)
    end
    if delay then
      vim.uv.sleep(delay)
    end
    local verdicts = {}
    for _, n in ipairs(names) do
      verdicts[#verdicts + 1] = { plugin = n, verdict = n:find("evil") and "block" or "approve", risk = n:find("evil") and "critical" or "none", summary = "checked " .. n, findings = {} }
    end
    local reply = "All read.\n\n```" .. (text:match("vimmune%-%x+") or "vimmune") .. "\n" .. vim.json.encode({ verdicts = verdicts }) .. "\n```\n"
    if forget and turn == 1 then
      reply = "All read.\n"
    end
    local id2 = "msg_" .. turn .. "b"
    ev({ type = "message_start", message = { id = id2, usage = { input_tokens = 50, cache_read_input_tokens = 1000 } } })
    ev({ type = "content_block_start", index = 0, content_block = { type = "text", text = "" } })
    for i = 1, #reply, 20 do
      ev({ type = "content_block_delta", index = 0, delta = { type = "text_delta", text = reply:sub(i, i + 19) } })
    end
    ev({ type = "content_block_stop", index = 0 })
    ev({ type = "message_delta", usage = { output_tokens = 60 } })
    out({ type = "result", subtype = "success", is_error = false, total_cost_usd = 0.01, usage = { output_tokens = 100 } })
  end
end
