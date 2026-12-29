-- agent/ms_router.lua
-- Declarative multi-stage routing. Tool-specific knowledge lives in PROFILES
-- (or in tool.manifest.ms, which takes precedence). turn.lua stays generic.
local utils = require("utils")
local markers = require("protocol.markers") -- [AUDIT A1]
local logger = require("logger")
local command_executor = require("command_executor")
local tool_registry = require("tool_registry")
local multi_stage_executor = require("multi_stage_executor")
local M = {}
local function utf8_safe_truncate(s, max_len)
  return utils.utf8_safe_truncate(s, max_len) -- [MSV4:utf8-truncate]
end
--- Compute initial_payload for a multi-stage episode entry.
-- Pure function: no side effects, no external state.
-- @param profile: resolved tool profile (may have .read_only, .policy.max_steps)
-- @param has_payload: boolean, whether the command carried a payload
-- @param payload_body: string, the raw payload text (nil if no payload)
-- @return string|nil: "" for bare episode entry, payload_body if present, nil otherwise
function M.compute_initial_payload(profile, has_payload, payload_body)
  return (has_payload and payload_body)
      or ((profile.read_only or ((profile.policy or {}).max_steps or 1) > 1) and "")
      or nil
end
--- Content stored in history for the assistant turn that precedes a multi-stage episode.
-- Pure function: no side effects, no external state.
-- [MSV8:cmd-echo] Returns the reply byte-intact, only outer whitespace trimmed. The command
-- block MUST be preserved: it is the agent's own record of what it invoked, and the
-- [MULTI-STAGE RESULT] message that follows is meaningless without it. This mirrors the direct
-- lane in context/command_flow.lua, which stores utils.trim(raw_content) including the block.
-- @param content string|nil: raw assistant reply
-- @return string: trimmed content, possibly empty
function M.storage_content(content)
  return utils.trim(content or "")
end
local function default_has_payload(args)
  return utils.trim(args or "") ~= ""
end
local function rest_after_first_line(args)
  return args:match("^[^\r\n]+\r?\n(.*)") or ""
end
-- Built-in profiles. A tool may override any field via manifest.ms.
local PROFILES = {
  patch = {
    target = "first_line",
    has_payload = function(args)
      return (args:find("<<<<<<< SEARCH", 1, true) or args:find("=======", 1, true)) ~= nil
    end,
    success_criteria = "The SEARCH/REPLACE blocks match the actual file content exactly. The patch applies without [PATCH FAILED]. The resulting file is syntactically valid.",
  },
  create_file = {
    target = "first_line",
    has_payload = function(args)
      return utils.trim(rest_after_first_line(args)) ~= ""
    end,
    success_criteria = "The file is created successfully. The content is syntactically valid for the target language and matches the stated goal.",
  },
  delegate_plan = {
    target = "none",
    has_payload = default_has_payload,
    success_criteria = "The payload is valid JSON with a non-empty plan array and a descriptive memo.",
  },
}
-- [MSV2:contract-v1] manifest.ms is the single source of episode policy.
local function resolve_profile(tool_name)
    local manifest = tool_registry.get_manifest(tool_name)
    local ms = manifest and manifest.ms
    local base = PROFILES[tool_name] or {}
    local policy = (ms and ms.policy) or {}
    return {
        target = (ms and ms.target) or base.target or "none",
        has_payload = (ms and ms.has_payload) or base.has_payload or default_has_payload,
        success_criteria = (ms and ms.success_criteria) or base.success_criteria
            or string.format("Tool '%s' executes successfully without errors. The payload is syntactically valid and produces the expected result.", tool_name),
        dedup = (ms and ms.dedup) or base.dedup or ((ms and ms.target or base.target) == "first_line" and "target" or "exact"),
        read_only = (ms and ms.read_only) or false,
        policy = {
            max_steps = policy.max_steps or 1,
            hitl_on_mutate = policy.hitl_on_mutate or false,
            retry_on_fail = (policy.retry_on_fail ~= false),
        },
        build_context = ms and ms.build_context or nil,
        observe = ms and ms.observe or nil,
        crystallize = ms and ms.crystallize or nil,
        is_mutation = manifest and manifest.is_mutation or false,
        -- [MSV5:mutation-domain] disk | external | none (never guess "disk" for non-file tools)
        mutation_domain = (ms and ms.mutation_domain)
            or ((((ms and ms.target) or base.target) == "first_line") and "disk")
            or ((ms and ms.read_only) and "none")
            or ((manifest and manifest.is_mutation) and "external")
            or "none",
    }
end
-- Tool outputs and engine injections are stored as role="user" but are NOT the task.
-- [AUDIT A1] The list now lives in protocol/markers.lua (M.NOISE_PREFIXES) so the router
-- no longer owns a private copy that can drift from the rest of the protocol vocabulary.
-- is_real_user_message() below STILL compares with head:sub(1, #p) == p -- deliberately
-- NOT switched to markers.match_head(); this refactor must not change runtime behaviour.
local NOISE_PREFIXES = markers.NOISE_PREFIXES
local function is_real_user_message(content)
  if not content or utils.trim(content) == "" then return false end
  local head = utils.trim(content)
  for _, p in ipairs(NOISE_PREFIXES) do
    if head:sub(1, #p) == p then return false end
  end
  return true
end
local function find_task_context(history)
  for i = #history, 1, -1 do
    local m = history[i]
    if m.role == "user" and m.kind ~= "tool" and m.kind ~= "engine" and is_real_user_message(m.content) then -- [MSV4:msg-kind]
      return m.content
    end
  end
  for i = 1, #history do
    local m = history[i]
    if m.role == "user" and m.content and m.content:match("^TASK:") then
      return m.content
    end
  end
  return ""
end
--- Route a model response through multi-stage if applicable.
-- @return nil (no routing) | {action="duplicate"} | {action="run", ...}
function M.route(content, agent_name, agent_cfg, ctx, config, deps, turn)
  if not (agent_cfg.use_selective_multi_stage and agent_cfg.multi_stage_tools) then return nil end
  local parser = command_executor.new(ctx, agent_name)
  local parsed_cmd = parser:parse_command(content)
  if not parsed_cmd or not parsed_cmd:find(":", 1, true) then return nil end
  local tool_name = utils.trim(parsed_cmd:match("^([^:]+)") or "")
  -- [MSV4:ms-wildcard] support prefix patterns like "mcp_browser_*"
  if not tool_registry.is_ms_tool(agent_cfg, tool_name) then return nil end
  -- [MSV2:doc-reveal-guard] "mcp_server:subcommand" is a docs request, not an execution intent
  do
    local t = tool_registry.tools[tool_name]
    local colon0 = parsed_cmd:find(":", 1, true)
    local args0 = utils.trim(parsed_cmd:sub(colon0 + 1))
    if t and t.is_mcp then
      for _, cmd in ipairs(t.mcp_commands or {}) do
        if args0 == cmd.name then return nil end
      end
    end
  end
  -- [MSV3:cb-router] MS lane must respect circuit breaker cooldowns
  local cb = config.CIRCUIT_BREAKER
  if cb and cb.enabled and ctx.circuit_breaker_state then
    local e = ctx.circuit_breaker_state[tool_name]
    if e and e.triggered_turn then
      local until_turn = e.triggered_turn + cb.cooldown_turns
      if ctx.current_turn and ctx.current_turn >= until_turn then
        e.failures = 0
        e.triggered_turn = nil
      elseif ctx.current_turn then
        local remaining = until_turn - ctx.current_turn
        ctx:add_message(agent_name, "user", string.format(
          "[SYSTEM: CIRCUIT BREAKER] Tool '%s' is in cooldown (%d turn(s) left). Try a different approach or tool.",
          tool_name, remaining))
        return { action = "circuit_breaker" }
      end
    end
  end
  local colon = parsed_cmd:find(":", 1, true)
  local args = utils.trim(parsed_cmd:sub(colon + 1))
  local profile = resolve_profile(tool_name)
  local file_path = nil
  if profile.target == "first_line" and args ~= "" then
    file_path = utils.trim(args:match("^[^\r\n]+") or "")
    if file_path == "" then file_path = nil end
  end
  local has_payload = profile.has_payload(args) and true or false
  -- [MSV2:dedup-policy] target: short marker only for bare declarations; exact: full command; none: skip
  local dedup_policy = profile.dedup or "exact"
  local is_dup = false
  if dedup_policy ~= "none" then
    is_dup = ctx:is_duplicate_command(parsed_cmd)
    if not is_dup and dedup_policy == "target" and not has_payload then
      local short_key = tool_name .. ((file_path and file_path ~= "") and (":" .. file_path) or "")
      if ctx.is_ms_executed and ctx:is_ms_executed(short_key) then is_dup = true end
    end
  end
  if is_dup then
    logger.warn(string.format("[MS ROUTER] Duplicate MS command blocked: %s", tool_name))
    ctx:add_message(agent_name, "user",
      string.format("[SYSTEM: DUPLICATE COMMAND BLOCKED] Already executed successfully (multi-stage):\n||| COMMAND |||\n%s\n||| END_COMMAND |||\nDo NOT repeat it blindly. If you need ANOTHER change to this target, re-issue the SAME SHORT FORM (tool_name:<path>, no payload) — the dedup key is cleared after every successful mutation, so the short form is accepted again. NEVER paste file content or SEARCH/REPLACE blocks.", parsed_cmd), "engine") -- [MSV6:dedup-hint] [MS-SHORTFORM] steers back to the short form instead of demanding a payload
    return { action = "duplicate" }
  end
  local payload_body = (profile.target == "first_line") and rest_after_first_line(args) or args
  -- Opt-in fast path: a complete, already-valid payload is executed by the normal
  -- command flow instead of being regenerated by the worker.
  if agent_cfg.ms_fast_path and has_payload then
    local parsers = require("multi_stage_executor.parsers")
    local ok = parsers.validate_payload(tool_name, payload_body)
    if ok then
      logger.info(string.format("[MS ROUTER] Fast path: valid payload for '%s', executing directly", tool_name))
      return nil
    end
  end
  local limits = config.LIMITS
  local max_ctx_chars = math.floor(
    (limits.MAX_CONTEXT - limits.RESERVED_OUTPUT - limits.SYSTEM_PROMPT_ESTIMATE)
    * 0.3 * (limits.CHARS_PER_TOKEN or 3.5))
  max_ctx_chars = math.max(2000, max_ctx_chars)
  local history = ctx.history[agent_name] or {}
  local task_context = utf8_safe_truncate(find_task_context(history), max_ctx_chars)
  -- The agent's own reasoning before the command block is valuable: keep it.
  local marker_pos = content:find("||| COMMAND |||", 1, true)
  local reasoning = marker_pos and utils.trim(content:sub(1, marker_pos - 1)) or ""
  reasoning = utf8_safe_truncate(reasoning, 4000)
  local reasoning_block = ""
  if reasoning ~= "" then
    reasoning_block = "\nAgent reasoning that led to this decision:\n" .. reasoning .. "\n"
  end
  local task_desc
  local payload_hint
  if has_payload then
    task_desc = string.format(
      "Original command issued by the agent:\n||| COMMAND |||\n%s\n||| END_COMMAND |||\n%s\nTask context:\n%s\n"
      .. "Refine and re-execute this command. Preserve the tool choice and intent. Change the payload ONLY where it is actually wrong.",
      parsed_cmd, reasoning_block, task_context)
    payload_hint = "Refine and execute the payload for this tool. Use the original command as the starting point; keep everything that is already correct."
  else
    task_desc = string.format(
      "The agent has declared intent to use tool '%s'%s.\n%s\nTask context:\n%s\n"
      .. "Generate the complete payload for this tool based on the reasoning and project state.",
      tool_name, file_path and (" on file '" .. file_path .. "'") or "", reasoning_block, task_context)
    payload_hint = string.format(
      "Generate a complete, valid payload for tool '%s'%s. Analyze the reasoning and context to determine what is needed. Ensure the payload is syntactically correct.",
      tool_name, file_path and (" targeting file '" .. file_path .. "'") or "")
  end
  local multi_exec = multi_stage_executor.new(ctx, agent_name, {
    max_iterations = agent_cfg.multi_stage_max_iterations or 3,
    max_context_chars = agent_cfg.multi_stage_max_context_chars, -- [MSV2:ctx-chars] nil -> executor default
    file_path = file_path,
  })
  logger.info(string.format("[MS ROUTER] Routing '%s' through multi-stage (payload=%s)", tool_name, tostring(has_payload)))
  return {
    action = "run",
    multi_exec = multi_exec,
    task_desc = task_desc,
    label = "SELECTIVE MULTI-STAGE",
    intent_params = {
      tool_name = tool_name,
      payload_hint = payload_hint,
      success_criteria = profile.success_criteria,
      file_path = file_path,
      profile = profile, -- [MSV2:profile-passthrough]
      reasoning_excerpt = utf8_safe_truncate(reasoning, 300), -- [MSV5:intent-echo]
      -- [MSV4:mixed-siblings] read-only episodes OR multi-step episodes may switch siblings
      episode_tools = (function()
        local pol = profile.policy or {}
        local mixed = (pol.max_steps or 1) > 1
        if not (profile.read_only or mixed) then return nil end
        local t = tool_registry.tools[tool_name]
        local list, seen = {}, {}
        local function add(name)
          if seen[name] then return end
          if tool_registry.tools[name] and tool_registry.is_tool_allowed(agent_cfg, name) then
            seen[name] = true; list[#list + 1] = name
          end
        end
        -- [MSV6:episode-groups] explicit group (manifest.ms.episode_group -> config.EPISODE_GROUPS)
        local ms_def = t and t.manifest and t.manifest.ms
        local group_name = ms_def and ms_def.episode_group
        local group = group_name and ((config.EPISODE_GROUPS or {})[group_name])
        if type(group) == "table" then
          for _, n in ipairs(group.tools or group) do add(n) end
        elseif t and t.mcp_parent then
          for name, def in pairs(tool_registry.tools) do
            local dms = def.manifest and def.manifest.ms
            if def.mcp_parent == t.mcp_parent and dms and (dms.read_only or mixed) then add(name) end
          end
        end
        if #list == 0 then return nil end
        add(tool_name)
        table.sort(list)
        return list
      end)(),
      initial_payload = M.compute_initial_payload(profile, has_payload, payload_body), -- [MSV5:mixed-bare]
    },
  }
end
return M