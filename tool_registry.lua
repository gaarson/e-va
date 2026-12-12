local M = {
    tools = {}
}
local logger = require("logger")
local utils = require("utils")
--- Robust tool_name:args splitter.
--- Finds the FIRST ':' separator. tool_name must be alphanumeric+underscore+dot only.
--- Returns (tool_name, args) or (nil, error_msg).
function M.split_tool_and_args(action_string)
    if not action_string or type(action_string) ~= "string" then
        return nil, "Action string is nil or not a string"
    end
    local idx = action_string:find(":")
    if not idx then
        -- No colon: entire string is the tool name, no args
        local name = utils.trim(action_string)
        if name == "" then
            return nil, "Empty action string"
        end
        if not name:match("^[A-Za-z0-9_%.%-]+$") then
            return nil, string.format("Invalid tool name '%s': contains whitespace or special characters.", name)
        end
        return name, ""
    end
    local tool_name = utils.trim(action_string:sub(1, idx - 1))
    local args = action_string:sub(idx + 1)
    if tool_name == "" then
        return nil, "Empty tool name before ':' separator"
    end
    if not tool_name:match("^[A-Za-z0-9_%.%-]+$") then
        return nil, string.format("Invalid tool name '%s': contains whitespace or special characters.", tool_name)
    end
    return tool_name, args
end
function M.register(name, description, usage, handler, multi_stage_doc, manifest, no_arg_ok, extra)
    if type(handler) ~= "function" then
        logger.error("Failed to register tool: " .. name .. " (handler must be a function)")
        return
    end
    local tool = { desc = description, usage = usage, exec = handler, multi_stage_doc = multi_stage_doc, manifest = manifest, no_arg_ok = (no_arg_ok == true) }
    if extra and type(extra) == "table" then
        for k, v in pairs(extra) do tool[k] = v end
    end
    M.tools[name] = tool
    -- [FIX3] Any registration (including dynamic MCP children/parents at runtime) invalidates
    -- the cached manifest, so a stale manifest can never be served after tools change.
    -- Runtime lookup form: clear_manifest_cache is defined further down in this module.
    if type(M.clear_manifest_cache) == "function" then M.clear_manifest_cache() end
end
--- Get the manifest table for a registered tool.
function M.get_manifest(tool_name)
    local tool = M.tools[tool_name]
    if not tool then return nil end
    return tool.manifest
end
-- [MSV5:classify-single-source] false => failure; nil/true => success; throw => failure.
-- Signal FAILURE/ERROR always wins. Single source for runner + executor.
function M.classify_result(tool_name, result)
    local tool = M.tools[tool_name]
    local mf = tool and tool.manifest
    local inp = type(result) == "table" and result or { output = tostring(result or "") }
    local sig = tostring(inp.signal or "")
    if sig == "FAILURE" or sig == "ERROR" then return false, "signal=" .. sig end
    if not (mf and type(mf.classify) == "function") then return true, nil end
    local pok, verdict, err = pcall(mf.classify, inp)
    if not pok then return false, "classify hook crashed: " .. tostring(verdict) end
    if verdict == false then return false, err or "classify=false" end
    return true, nil
end
-- [MSV4:ms-wildcard] exact name, trailing '*' prefix, or '*'
function M.is_ms_tool(agent_cfg, tool_name)
    if not agent_cfg or not agent_cfg.multi_stage_tools then return false end
    for _, t in ipairs(agent_cfg.multi_stage_tools) do
        if t == tool_name or t == "*" then return true end
        if t:sub(-1) == "*" then
            local prefix = t:sub(1, -2)
            if tool_name:sub(1, #prefix) == prefix then return true end
        end
    end
    return false
end
local function is_tool_allowed(agent_cfg, tool_name)
    if not agent_cfg or not agent_cfg.allowed_tools then return false end
    for _, allowed in ipairs(agent_cfg.allowed_tools) do
        if allowed == tool_name or allowed == "*" then return true end
        if allowed:sub(-1) == "*" then
            local prefix = allowed:sub(1, -2)
            if tool_name:sub(1, #prefix) == prefix then
                return true
            end
            -- MCP parent: pattern "mcp_browser_*" also allows parent "mcp_browser"
            local base = prefix:sub(1, -2)  -- strip trailing "_"
            if base and tool_name == base and M.tools[tool_name] and M.tools[tool_name].is_mcp then
                return true
            end
        end
    end
    return false
end
function M.execute(action_string, ctx, agent_name)
    local config = ctx.config
    local agent_cfg = config.AGENTS[agent_name]
    local cmd_name, cmd_args = M.split_tool_and_args(action_string)
    if not cmd_name then
        return { output = "\n[ERROR]: Malformed command syntax: " .. tostring(cmd_args) .. ". Use ||| COMMAND |||\ntool:args\n||| END_COMMAND |||", signal = nil }
    end
    local tool = M.tools[cmd_name]
    if not tool then
        return { output = "\n[ERROR]: Unknown command '" .. cmd_name .. "'.", signal = nil }
    end
    if not is_tool_allowed(agent_cfg, cmd_name) then
        return { output = "\n[SECURITY DENY]: Agent '" .. agent_name .. "' is not authorized to use tool '" .. cmd_name .. "'.", signal = "DENIED" } -- [MSV4:denied-signal]
    end
    -- MCP PARENT: bare call → list all sub-commands
    if tool.is_mcp and cmd_args == "" then
        local lines = { "[MCP_COMMANDS: " .. cmd_name .. "]" }
        for _, cmd in ipairs(tool.mcp_commands or {}) do
            table.insert(lines, string.format("- %s: %s", cmd.name, cmd.desc))
        end
        table.insert(lines, "[END_MCP_COMMANDS]")
        -- [DOCS-LEDGER] doc_only: this response IS documentation, not tool output. Downstream
        -- context layers must exempt it from the tool_output_cap truncation.
        return { output = table.concat(lines, "\n"), signal = nil, doc_only = true }
    end
    -- MCP PARENT: non-empty args → check if it's a sub-command name (bare, no JSON)
    if tool.is_mcp and cmd_args ~= "" then
        local trimmed_arg = utils.trim(cmd_args)
        for _, cmd in ipairs(tool.mcp_commands or {}) do
            if trimmed_arg == cmd.name then
                local child_name = cmd_name .. "_" .. cmd.name
                local child_tool = M.tools[child_name]
                if child_tool then
                    local doc = M.render_doc(child_name, agent_cfg) or ("[TOOL_DOCS: " .. child_name .. "]")
                    return { output = doc, signal = nil, doc_only = true }
                end
            end
        end
        -- Not a recognized sub-command name; fall through to normal execution
    end
    -- Lazy doc: empty args on a tool that requires args → return documentation
    if cmd_args == "" and not tool.no_arg_ok then
        local doc = M.render_doc(cmd_name, agent_cfg) or ("[TOOL_DOCS: " .. cmd_name .. "]")
        return { output = doc, signal = nil, doc_only = true }
    end
    -- FIX: pass cmd_args as the first argument, as tool handlers expect (args, ctx, agent_name)
    local status, res = pcall(tool.exec, cmd_args, ctx, agent_name)
    if not status then
        logger.error("Tool execution FATAL (" .. cmd_name .. ")", res)
        return { output = "\n[FATAL ERROR IN TOOL " .. cmd_name .. "]: " .. tostring(res), signal = nil }
    end
    -- FIX: Ensure tool returns a table with 'output' field to prevent downstream crashes
    if type(res) ~= "table" then
        res = { output = tostring(res) }
    elseif not res.output then
        res.output = ""
    end
    -- [DOCS-LEDGER] First-call docs are NO LONGER prepended to the tool output. Prepending
    -- corrupted payloads (patch diffs, JSON args echoed back) and the text was destroyed by
    -- history compaction / tool_output_cap truncation anyway. Instead the doc is enqueued into
    -- ctx.tool_docs_pending and delivered later as a dedicated <tool_docs> block inside the
    -- recency section, which is assembled first and therefore survives truncation-from-end.
    -- Still scoped PER AGENT: ctx is shared across agents (ARCHITECT/CODER) and each agent may
    -- have a different allowed_tools set / [MS] tagging, so docs print once per agent.
    -- Keyed as _tools_first_call_seen[agent_name][tool_name].
    if cmd_args ~= "" and not tool.no_arg_ok then
        M.maybe_queue_docs(ctx, agent_name, cmd_name, agent_cfg)
    end
    return res
end
--- [FIX1] Reset the per-agent first-call documentation tracking table.
-- Called from context/state.lua M.reset() so a fresh session re-prints docs once.
function M.reset_first_call_docs(ctx)
    if type(ctx) ~= "table" then return end
    rawset(ctx, "_tools_first_call_seen", {})
    rawset(ctx, "tool_docs_pending", {})
end
-- ============================================================================
-- [DOCS-LEDGER] Structured documentation ledger + deferred delivery queue
-- ============================================================================
--- Normalize a legacy boolean ledger value into a structured entry.
-- Old format: _tools_first_call_seen[agent][tool] = true (docs were prepended inline).
-- New format: { tool, agent, queued, delivered, turn, ts, source }.
local function _ledger_entry(seen_map, tool_name)
    local v = seen_map[tool_name]
    if v == nil then return nil end
    if type(v) ~= "table" then
        v = { tool = tool_name, agent = "_default", queued = true, delivered = (v == true), legacy = true }
        seen_map[tool_name] = v
    end
    return v
end
--- Enqueue a tool's documentation for deferred delivery into the next context build.
-- Idempotent per (agent, tool): returns false when already queued or already delivered.
-- @return boolean true if a new entry was appended to ctx.tool_docs_pending
function M.maybe_queue_docs(ctx, agent_name, tool_name, agent_cfg)
    if type(ctx) ~= "table" or not tool_name then return false end
    if not M.tools[tool_name] then return false end
    local per_agent = rawget(ctx, "_tools_first_call_seen")
    if type(per_agent) ~= "table" then
        per_agent = {}
        rawset(ctx, "_tools_first_call_seen", per_agent)
    end
    local agent_key = agent_name or "_default"
    local seen = per_agent[agent_key]
    if type(seen) ~= "table" then
        seen = {}
        per_agent[agent_key] = seen
    end
    local entry = _ledger_entry(seen, tool_name)
    -- Already delivered (or legacy inline-delivered): never re-queue.
    if entry and entry.delivered then return false end
    local pending = rawget(ctx, "tool_docs_pending")
    if type(pending) ~= "table" then
        pending = {}
        rawset(ctx, "tool_docs_pending", pending)
    end
    for _, rec in ipairs(pending) do
        if rec.tool == tool_name and (not rec.agent or rec.agent == agent_key) then return false end
    end
    local doc = M.render_doc(tool_name, agent_cfg)
    if not doc then return false end
    local turn = rawget(ctx, "current_turn")
    table.insert(pending, {
        tool = tool_name,
        agent = agent_key,
        turn = turn,
        ts = os.time(),
        source = (entry and entry.source) or "first_call",
        doc = doc,
    })
    seen[tool_name] = {
        tool = tool_name, agent = agent_key, queued = true, delivered = false,
        turn = turn, ts = os.time(), source = (entry and entry.source) or "first_call",
    }
    return true
end
--- Mark queued docs as delivered so they are never re-queued.
-- Called by the context builder once a <tool_docs> block has been injected into a prompt.
function M.confirm_docs_delivered(ctx, agent_name, tool_names)
    if type(ctx) ~= "table" or not tool_names then return end
    local per_agent = rawget(ctx, "_tools_first_call_seen")
    if type(per_agent) ~= "table" then return end
    local seen = per_agent[agent_name or "_default"]
    if type(seen) ~= "table" then return end
    for _, name in ipairs(tool_names) do
        local entry = _ledger_entry(seen, name)
        if entry then
            entry.delivered = true
            entry.queued = false
            entry.delivered_turn = rawget(ctx, "current_turn")
        end
    end
end
-- Manifest cache: persists across turns to avoid regenerating
M._manifest_cache = {}
M._manifest_cache_key = nil
--- [DOCS-LEDGER] Unified documentation renderer.
-- Single source of truth for every place that needs a tool's full docs: lazy bare-call reveal,
-- first-call deferred delivery, MCP child reveal and the multi-stage worker prompt.
-- Returns a self-contained <tool_docs> block, or nil when the tool is unknown.
function M.render_doc(tool_name, agent_cfg)
    local body = M.get_detailed_tool_info(tool_name, agent_cfg)
    if not body then return nil end
    -- [DOCS-LEDGER] Two contracts must hold simultaneously:
    --  1. Human/legacy: the bare-call and MCP-reveal paths have always answered with a
    --     [TOOL_DOCS: name] ... [END_TOOL_DOCS] envelope, and tests + prompts key off it.
    --  2. Machine: builder.confirm_tool_docs() and recheck_doc_eviction() locate delivery by the
    --     '<tool_docs name="X"' tag, so that tag must be present verbatim inside the block.
    -- Emitting the legacy envelope AROUND the tagged block satisfies both without duplication of body.
    return string.format("[TOOL_DOCS: %s]\n<tool_docs name=\"%s\">\n%s\n</tool_docs>\n[END_TOOL_DOCS]",
        tool_name, tool_name, body)
end
-- Get detailed tool info for a specific tool (lazy loading).
-- Thin wrapper kept for backward compatibility; render_doc() is the public entry point.
function M.get_detailed_tool_info(tool_name, agent_cfg)
    agent_cfg = agent_cfg or {}
    local tool = M.tools[tool_name]
    if not tool then return nil end
    local is_ms = M.is_ms_tool(agent_cfg, tool_name) -- [MSV4:ms-wildcard]
    local extra = ""
    if is_ms and tool.multi_stage_doc then
        extra = "\n**MULTI-STAGE BEHAVIOR**: " .. tool.multi_stage_doc
    elseif is_ms then
        extra = "\n**MULTI-STAGE BEHAVIOR**: This tool routes through Intent → Generate → Execute → Review cycle for quality control."
    end
    return string.format("### Tool: `%s`\n**Description**: %s\n**Usage Example**:\n%s%s", tool_name, tool.desc, tool.usage or "", extra)
end
function M.generate_tool_manifest(allowed_tools, agent_cfg)
    agent_cfg = agent_cfg or {}
    local multi_stage_tools = {}
    if agent_cfg.multi_stage_tools then
        for _, t in ipairs(agent_cfg.multi_stage_tools) do
            multi_stage_tools[t] = true
        end
    end
    if not allowed_tools or #allowed_tools == 0 then
        return "\n[SYSTEM WARNING]: You have NO tools assigned. You can only analyze context and chat."
    end
    -- [FIX3] Cache key now also encodes the live tool count and the selective-MS flag, so a
    -- manifest built before MCP registration (or for a different MS policy) cannot be reused.
    local n = 0
    for _ in pairs(M.tools) do n = n + 1 end
    M._tool_count = n
    local cache_key = table.concat(allowed_tools, ",") .. "|compact|" .. table.concat(agent_cfg.multi_stage_tools or {}, ",")
        .. "|n=" .. tostring(n) .. "|sel=" .. tostring(agent_cfg.use_selective_multi_stage)
    if M._manifest_cache_key == cache_key and M._manifest_cache[cache_key] then
        return M._manifest_cache[cache_key]
    end
    local has_all = false
    for _, allowed in ipairs(allowed_tools) do
        if allowed == "*" then has_all = true end
    end
    local tools_to_list = {}
    if has_all then
        for name, tool in pairs(M.tools) do table.insert(tools_to_list, {name = name, tool = tool}) end
    else
        for _, pattern in ipairs(allowed_tools) do
            if pattern:sub(-1) == "*" then
                local prefix = pattern:sub(1, -2)
                for tool_name, tool_def in pairs(M.tools) do
                    if tool_name:sub(1, #prefix) == prefix then
                        table.insert(tools_to_list, {name = tool_name, tool = tool_def})
                    end
                end
                -- Also include MCP parent (e.g. "mcp_browser" for pattern "mcp_browser_*")
                local base_name = prefix:sub(1, -2)  -- strip trailing "_"
                if base_name and M.tools[base_name] and M.tools[base_name].is_mcp then
                    table.insert(tools_to_list, {name = base_name, tool = M.tools[base_name]})
                end
            else
                if M.tools[pattern] then table.insert(tools_to_list, {name = pattern, tool = M.tools[pattern]}) end
            end
        end
    end
    table.sort(tools_to_list, function(a, b) return a.name < b.name end)
    local doc = {
        "## TOOLCHAIN INTERFACE",
        "> Commands execute from the **END** of your response. Place final command last.",
        "",
        "### COMMAND SYNTAX (MANDATORY)",
        "ALL tool invocations MUST use EXACTLY this format:\n",
        "||| COMMAND |||",
        "tool_name:arguments",
        "||| END_COMMAND |||",
        "\n- Markers on their OWN lines. Use at least 3 pipes (|) per marker; more also works.",
        "- Arguments are passed VERBATIM after the first colon. Check each tool's args: annotation: raw means a plain string (NEVER wrap it in JSON), json means a JSON object.",
        "- NO function-calling JSON. NO plain-text without markers.",
        "",
        "### LAZY DOCUMENTATION",
        "To get full usage docs for ANY tool, issue it with **NO arguments**:\n",
        "||| COMMAND |||",
        "tool_name",
        "||| END_COMMAND |||",
        "\nThe system will respond with `[TOOL_DOCS: tool_name]` containing complete syntax and examples. Then re-issue the command correctly.",
        "- On its FIRST real invocation (with arguments) its full documentation is automatically queued and delivered to you in a later <tool_docs_pending> block, so you do not need to request it separately.",
        "- Tools marked as accepting no arguments never auto-print docs; call them bare only if you want to re-read their usage.",
        "",
        "### ALLOWED TOOLS"
    }
    -- [MS-LEGEND-GATE] The MULTI-STAGE TOOLS legend is only meaningful for an agent that actually
    -- HAS a multi-stage tool. ARCHITECT lists no patch and no create_file, yet the legend used to
    -- render for it too, declaring the short form mandatory for tools it cannot even call.
    local any_ms = false
    for _, item in ipairs(tools_to_list) do
        -- SKIP MCP children (hidden behind their parent)
        if item.tool.mcp_parent then
            -- skip
        else
            local is_ms = M.is_ms_tool(agent_cfg, item.name) -- [MSV4:ms-wildcard]
            if is_ms then any_ms = true end
            local ms_tag = is_ms and " [MS]" or ""
            local mcp_tag = item.tool.is_mcp and " [MCP]" or ""
            -- [ARG-FMT] Suffix is CONCATENATED after the formatted name+tags line so the
            -- "`name` [MS]" adjacency asserted by tests stays intact.
            -- [MS-SHORTFORM] Manifest is resolved ONCE, before the arg_suffix branch, so the
            -- multi-stage override below can inspect mf.ms without a second lookup.
            local mf = item.tool.manifest
            local arg_suffix
            if item.tool.is_mcp then
                arg_suffix = " — args: bare to list sub-commands, then mcp_<server>_<tool>:<json>"
            else
                -- [ARG-FMT] Format is declared by the tool itself in its manifest. No fallback:
                -- an undeclared format means no signature line, never a guessed 'raw'.
                local fmt = (mf and type(mf.args_format) == 'string') and mf.args_format or nil
                if fmt and fmt ~= 'none' then arg_suffix = " — args: " .. fmt end
                -- [MS-SHORTFORM] For multi-stage tools whose payload is taken from the FIRST LINE
                -- (patch / create_file) the manifest's own args_format ends with an instruction to
                -- paste the ENTIRE payload. That is literally the last thing the model reads before
                -- emitting the command, so it copies it and burns thousands of tokens on a body the
                -- worker regenerates anyway. The override must WIN over args_format.
                if is_ms and mf and mf.ms and mf.ms.target == "first_line" then
                    arg_suffix = " — args: SHORT FORM REQUIRED: " .. item.name .. ":<path> — PATH ONLY, NO payload. An isolated worker episode generates the content. Never paste file content or SEARCH/REPLACE blocks here."
                end
            end
            table.insert(doc, string.format("- `%s`%s%s: %s", item.name, ms_tag, mcp_tag, item.tool.desc or "") .. (arg_suffix or ""))
        end
    end
    -- [MS-LEGEND-GATE] Conditional append. Text is word-for-word identical to the former static
    -- array version; only its placement changed, so it no longer leaks to non-MS agents.
    if any_ms then
        table.insert(doc, "")
        table.insert(doc, "### MULTI-STAGE TOOLS")
        table.insert(doc, "Tools tagged [MS] accept a SHORT-FORM declaration: tool_name:<path> with NO payload.")
        table.insert(doc, "For patch and create_file the SHORT FORM IS THE REQUIRED FORM. Never paste file content or SEARCH/REPLACE blocks yourself — an isolated worker episode generates the payload. Pasting it burns your context and is regenerated anyway.")
        table.insert(doc, "Declare the bare tool name to re-read its docs.")
    end
    table.insert(doc, "")
    table.insert(doc, "### SYSTEM ANNOTATIONS")
    table.insert(doc, "- IGNORE `<system-memory>` TAGS in history. Internal bookkeeping only.")
    table.insert(doc, "")
    table.insert(doc, "### VISUAL CONTEXT")
    table.insert(doc, "Images in `.e-va-conf/pictures/` are auto-attached each turn.")
    local result = table.concat(doc, "\n")
    M._manifest_cache[cache_key] = result
    M._manifest_cache_key = cache_key
    return result
end
-- Clear manifest cache (call when tools change)
-- Clear manifest cache (call when tools change)
function M.clear_manifest_cache()
M._manifest_cache = {}
M._manifest_cache_key = nil
end

--- Corrective syntax instruction, re-injected when a model emits non-native tool calls.
-- @param agent_cfg table agent config (allowed_tools / multi_stage_tools)
-- @param tool_name string|nil tool the model tried to call
-- @param full boolean also append the complete tool manifest
function M.get_command_syntax_reminder(agent_cfg, tool_name, full)
agent_cfg = agent_cfg or {}
local out = {
"### REQUIRED COMMAND SYNTAX",

"||| COMMAND |||",
"tool_name:arguments",
"||| END_COMMAND |||",

"",
"RULES:",
"- Markers on their OWN lines. NOTHING after ||| END_COMMAND |||.",
"- Exactly ONE command per reply.",
"- NO XML/function-calling tool tags (no <...> invoke-style tags), NO JSON function-calling payloads, NO code fences around the block.",
"- Arguments start right after the first ':' and are passed verbatim to the tool.",
}
local tool = tool_name and M.tools[tool_name]
if tool then
out[#out + 1] = ""
out[#out + 1] = M.get_detailed_tool_info(tool_name, agent_cfg)
if not is_tool_allowed(agent_cfg, tool_name) then
out[#out + 1] = string.format(
"NOTE: '%s' is NOT in your allowed_tools. Pick an allowed tool instead.", tool_name)
end
end
if full or not tool then
out[#out + 1] = ""
out[#out + 1] = M.generate_tool_manifest(agent_cfg.allowed_tools, agent_cfg)
end
return table.concat(out, "\n")
end

M.is_tool_allowed = is_tool_allowed

return M
