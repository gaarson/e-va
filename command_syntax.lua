-- command_syntax.lua
-- Non-native tool-invocation guard.
-- Detects function-calling dialects (<tool_call>, <function=...>, bare JSON, harmony tokens)
-- and renders a corrective instruction sourced from tool_registry.
--
-- Contract:
--   M.scan(raw, opts)  -> nil | { dialect, where, tool_name, snippet }
--   M.guard(ctx, agent, raw) -> nil | { type="RETRY_SYNTAX"|"ERROR", message, attempt, info }
--
-- Safety rules:
--   * If a valid ||| COMMAND ||| block exists, ONLY the tail after the last
--     ||| END_COMMAND ||| is scanned. Payload bytes are never inspected.
--   * Without markers, a STRUCTURAL call signature is required (paired tag with body,
--     JSON name/arguments pair, or a registered tool name). Prose mentions do not trigger.

local utils = require("utils")

local M = {}

-- Single source of truth for marker patterns (command_executor re-exports these).
M.START_MARKER_PAT = "^%s*|+%s*COMMAND%s*|+%s*\\*$"
M.END_MARKER_PAT   = "^%s*|+%s*END_COMMAND%s*|+%s*\\*$"

local DIALECTS = {
  { id = "tool_call",       open = "<tool_call>",     close = "</tool_call>" },
  { id = "tool_calls",      open = "<tool_calls>",    close = "</tool_calls>" },
  { id = "function_call",   open = "<function_call>", close = "</function_call>" },
  { id = "function_eq",     open = "<function=",      close = "</function>" },
  { id = "invoke",          open = "<invoke",         close = "</invoke>" },
  { id = "tool_use",        open = "<tool_use>",      close = "</tool_use>" },
  { id = "tool_code",       open = "<tool_code>",     close = "</tool_code>" },
  { id = "bracket_tool",    open = "[tool_call]",     close = "[/tool_call]" },
  { id = "python_tag",      open = "<|python_tag|>",  close = nil },
  { id = "tool_call_token", open = "<|tool_call|>",   close = nil },
  { id = "harmony",         open = "to=functions.",   close = nil },
}

local CALL_KEY_PAIRS = {
  { '"name"',      '"arguments"'  },
  { '"name"',      '"parameters"' },
  { '"function"',  '"arguments"'  },
  { '"tool"',      '"args"'       },
  { '"tool_name"', '"args"'       },
  { '"tool_name"', '"arguments"'  },
  { '"command"',   '"args"'       },
}

local function looks_like_call_payload(s)
  if not s or s == "" then return false end
  local low = s:lower()
  for _, pair in ipairs(CALL_KEY_PAIRS) do
    if low:find(pair[1], 1, true) and low:find(pair[2], 1, true) then return true end
  end
  return false
end

local function registry()
  local ok, reg = pcall(require, "tool_registry")
  if ok then return reg end
  return nil
end

local function mentions_registered_tool(body)
  local reg = registry()
  if not reg or not body then return false end
  local head = body:match("^%s*([%w_%.%-]+)")
  return head ~= nil and reg.tools[head] ~= nil
end

--- Split text at the LAST valid closing marker.
-- @return has_markers (bool), tail (string)
function M._split_at_markers(text)
  local lines = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do lines[#lines + 1] = line end
  local open_idx, last_end = nil, nil
  for i, l in ipairs(lines) do
    if not open_idx then
      if l:match(M.START_MARKER_PAT) then open_idx = i end
    elseif l:match(M.END_MARKER_PAT) then
      last_end = i
      open_idx = nil
    end
  end
  if not last_end then return false, text end
  local tail = {}
  for i = last_end + 1, #lines do tail[#tail + 1] = lines[i] end
  return true, table.concat(tail, "\n")
end

--- Remove fenced blocks that are clearly explanatory (```lua, ```text, ...).
-- JSON/tool fences and fences whose body looks like a call payload are kept.
function M._strip_explanatory_fences(s)
  return (s:gsub("```([%w_%-]*)\n(.-)```", function(lang, body)
    local l = (lang or ""):lower()
    -- Explicit JSON/tool fence: keep, it may BE the invocation.
    if l == "json" or l == "jsonc" or l == "tool" or l == "tool_call" then
      return "```" .. lang .. "\n" .. body .. "```"
    end
    -- Explicit non-JSON language (lua/text/python/...): ALWAYS explanatory.
    -- The payload heuristic must NOT override the language tag, otherwise a
    -- quoted example inside a code string keeps the fence alive.
    if l == "" and looks_like_call_payload(body) then
      return "```" .. lang .. "\n" .. body .. "```"
    end
    return " "
  end))
end

local function extract_tool_name(region, s, d, body)
  local after = region:sub(s + #d.open)
  if d.id == "function_eq" or d.id == "harmony" then
    return after:match("^%s*([%w_%.%-]+)")
  end
  if d.id == "invoke" then
    local n = body:match('name%s*=%s*"([^"]+)"')
    if n then return n end
  end
  for _, key in ipairs({ "name", "tool_name", "tool", "function" }) do
    local n = body:match('"' .. key .. '"%s*:%s*"([%w_%.%-]+)"')
    if n then return n end
  end
  return nil
end

--- Detect non-native tool invocation.
-- @param raw string model reply
-- @param opts table { ignore_code_fences = bool }
-- @return nil|table
function M.scan(raw, opts)
  opts = opts or {}
  if type(raw) ~= "string" or raw == "" then return nil end
  local text = raw:gsub("\r\n", "\n"):gsub("\r", "\n")

  local has_markers, tail = M._split_at_markers(text)
  local region, where
  if has_markers then
    where = "trailing"
    region = tail
    if utils.trim(region) == "" then return nil end
  else
    where = "no_markers"
    region = text
    if opts.ignore_code_fences ~= false then
      region = M._strip_explanatory_fences(region)
    end
  end

  local low = region:lower()
  for _, d in ipairs(DIALECTS) do
    local s = low:find(d.open, 1, true)
    if s then
      local e = d.close and low:find(d.close, s + #d.open, true) or nil
      local body
      if e then body = region:sub(s + #d.open, e - 1)
      else body = region:sub(s + #d.open, s + #d.open + 400) end

      local structural
      if where == "trailing" then
        -- Stricter: require paired tag with body AND positive evidence of invocation
        structural = (e ~= nil and utils.trim(body) ~= "") and
          (looks_like_call_payload(body) or mentions_registered_tool(body) or body:match("^%s*{") ~= nil)
      else
        -- Original lenient OR logic for no_markers
        structural =
          (e ~= nil and utils.trim(body) ~= "")
          or looks_like_call_payload(body)
          or mentions_registered_tool(body)
          or (body:match("^%s*{") ~= nil)
      end

      if structural then
        return {
          dialect   = d.id,
          where     = where,
          tool_name = extract_tool_name(region, s, d, body),
          snippet   = utils.trim(region:sub(s, math.min(#region, s + 240))),
        }
      end
    end
  end

  -- Bare / fenced JSON call without any markers
  if where == "no_markers" then
    local t = utils.trim(region)
    local candidate = t
    if t:sub(1, 1) ~= "{" then
      local lt = t:lower()
      if lt:find("```json", 1, true) or lt:find("```tool", 1, true) then
        candidate = t:match("%b{}") or ""
      else
        candidate = ""
      end
    end
    if candidate:sub(1, 1) == "{" and #candidate <= 4000 and looks_like_call_payload(candidate) then
      return {
        dialect   = "bare_json",
        where     = where,
        tool_name = extract_tool_name(candidate, 0, { id = "bare_json", open = "" }, candidate),
        snippet   = candidate:sub(1, 240),
      }
    end
  end

  return nil
end

--- Render the corrective instruction from tool_registry.
function M.build_correction(info, agent_cfg, attempt, max_n, flow)
  local reg = registry()
  local parts = {}

  parts[#parts + 1] = string.format(
    "[SYSTEM: INVALID TOOL SYNTAX - attempt %d/%d]\n" ..
    "Your previous reply was DISCARDED and was NOT stored in the conversation.\n" ..
    "Detected non-native invocation format: '%s'%s.\n" ..
    "This engine does NOT support function-calling tags or JSON tool calls. " ..
    "It parses ONLY the marker block shown below.",
    attempt, max_n, tostring(info.dialect),
    info.tool_name and (" (you tried to call '" .. info.tool_name .. "')") or "")

  if info.snippet and info.snippet ~= "" then
    parts[#parts + 1] = "What you emitted (truncated):\n" .. info.snippet
  end

  if reg and type(reg.get_command_syntax_reminder) == "function" then
    local full = (attempt > 1) or (flow and flow.syntax_reinject_manifest == true)
    parts[#parts + 1] = reg.get_command_syntax_reminder(agent_cfg, info.tool_name, full)
  else
    parts[#parts + 1] =
      "||| COMMAND |||\ntool_name:arguments\n||| END_COMMAND |||\n" ..
      "Markers on their OWN lines. Exactly ONE command. Nothing after the end marker."
  end

  parts[#parts + 1] =
    "Re-issue the SAME intended action NOW in the correct format. " ..
    "Output exactly ONE command block. Do not repeat the previous formatting. " ..
    "Do not put anything after ||| END_COMMAND |||."

  return table.concat(parts, "\n\n")
end

--- Stateful entry point. Updates ctx.syntax_retries[agent_name].
-- Resets the streak on any syntactically acceptable reply.
-- @return nil | { type = "RETRY_SYNTAX"|"ERROR", message, attempt, info }
function M.guard(ctx, agent_name, raw_content)
  if not ctx then return nil end
  local flow = (ctx.flow_config and ctx.flow_config.command_flow) or {}
  if flow.tool_syntax_guard == false then return nil end

  ctx.syntax_retries = ctx.syntax_retries or {}
  local info = M.scan(raw_content, { ignore_code_fences = flow.syntax_guard_ignore_code_fences })

  if not info then
    ctx.syntax_retries[agent_name] = 0
    return nil
  end

  local n = (ctx.syntax_retries[agent_name] or 0) + 1
  ctx.syntax_retries[agent_name] = n
  local max_n = flow.max_syntax_retries or 3
  local agent_cfg = (ctx.config and ctx.config.AGENTS and ctx.config.AGENTS[agent_name]) or {}
  local msg = M.build_correction(info, agent_cfg, n, max_n, flow)

  return {
    type    = (n >= max_n) and "ERROR" or "RETRY_SYNTAX",
    message = msg,
    attempt = n,
    info    = info,
  }
end

return M