-- context/builder.lua
-- Context building and prompt assembly extracted from context_flow.lua.
-- All functions take ctx (the context_flow instance) as the first argument.
local M = {}
local utils = require("utils")
local config_mod = require("context.config")
local images = require("context.images")
-- [ENV] Single source of truth for environment facts. render() is cached and cheap, so it is safe
-- to call on every turn from get_system_prompt().
local env = require("context.environment")
--- Single injection strategy: stable_append (KV-cache friendly).
--- Appends dynamic content as a separate user message at the end.
local function _stable_append(messages, recency, digest)
    local block = recency
    if digest and digest ~= "" then block = block .. "\n\n" .. digest end
    if block == "" then return end
    -- Remove any previous dynamic_context message to avoid accumulation
    for i = #messages, 1, -1 do
        if messages[i].role == "user" and messages[i].content:match("^<dynamic_context>") then
            table.remove(messages, i)
            break
        end
    end
    table.insert(messages, { role = "user", content = "<dynamic_context>\n" .. block .. "\n</dynamic_context>" })
end
-- ============================================================================
-- CONTEXT BUILDING
-- ============================================================================
--- Extracts file paths already present in chat_buffer history messages by scanning for <file_context path="..."> tags.
-- @param chat_buffer table of message tables with content strings
-- @return set (table with boolean values) of file paths already in history
local function extract_file_paths_from_chat_buffer(chat_buffer)
    local paths = {}
    local pattern = '<file_context%s+path="([^"]+)"'
    for _, msg in ipairs(chat_buffer) do
        if msg.content then
            for path in msg.content:gmatch(pattern) do
                paths[path] = true
            end
        end
    end
    return paths
end
function M.build_context(ctx, agent_name, agent_cfg, available_tokens)
    ctx._current_agent = agent_name -- [MSV5:reasoning-echo]
    local system_prompt = M.get_system_prompt(ctx, agent_cfg)
    local messages = { { role = "system", content = system_prompt } }
    local chat_buffer = {}
    local current_cost = 0
    local history = ctx.history[agent_name] or {}
    local estimate = function(t) return ctx:estimate_tokens(t, agent_cfg) end
    -- 1. Load history from the end FIRST (needed for deduplication)
    local overhead_estimate = math.ceil(#system_prompt / ctx.flow_config.token_estimation.chars_per_token)
    -- [FIX4] get_system_prompt() above already generated this exact manifest for this turn;
    -- reuse it instead of generating a second time (saves work + keeps cost accounting identical).
    local tr = require("tool_registry")
    local tools_manifest = ctx._last_manifest or tr.generate_tool_manifest(agent_cfg.allowed_tools, agent_cfg)
    local manifest_cost = estimate(tools_manifest)
    local chat_budget = math.max(0, available_tokens - overhead_estimate - manifest_cost - math.floor(available_tokens * 0.15)) -- 15% reserve for recency
    -- [MSV5:sticky-window] keep the prefix HEAD stable: move the window start in quanta,
    -- not one message per turn. Trades up to Q-1 messages of context for cache hits.
    local Q = (ctx.flow_config.context_injection or {}).window_quantum or 8
    if type(Q) ~= "number" or Q < 1 then Q = 1 end
    local required_start = #history + 1
    local acc = 0
    for i = #history, 1, -1 do
        local cost = estimate(history[i].content)
        if acc + cost < chat_budget then acc = acc + cost; required_start = i else break end
    end
    local start_idx = 1
    if required_start > 1 then
        start_idx = math.ceil(required_start / Q) * Q
        if start_idx > #history + 1 then start_idx = #history + 1 end
    end
    for i = start_idx, #history do
        local msg = history[i]
        table.insert(chat_buffer, { role = msg.role, content = msg.content })
        current_cost = current_cost + estimate(msg.content)
    end
    -- 3. Collect file paths already present in chat_buffer for deduplication
    local already_present_paths = extract_file_paths_from_chat_buffer(chat_buffer)
    -- 4. Estimate size of mandatory blocks (recency now knows about duplicates)
    -- [DOCS-LEDGER] collect deferred tool docs BEFORE assembling recency so they can be placed as
    -- the FIRST part of the block and therefore survive truncation-from-end.
    local doc_block, doc_items = M.collect_tool_docs(ctx, agent_name, agent_cfg)
    local recency = M.get_recency_block(ctx, already_present_paths, doc_block)
    -- [MSV5:recency-cap] enforce the configured recency budget (was dead config)
    do
        local max_rec = (ctx.flow_config.context_injection or {}).max_recency_tokens or 4000
        local cap_chars = math.floor(max_rec * (ctx.flow_config.token_estimation.chars_per_token or 3.5))
        if cap_chars > 0 and #recency > cap_chars then
            recency = utils.utf8_safe_truncate(recency, cap_chars) .. "\n...[RECENCY TRUNCATED: budget reached; use read_file/read_chunk for full content]"
        end
    end
    -- [DOCS-LEDGER] confirm delivery: only mark ledger entries as delivered when the doc text
    -- actually survived into the final prompt string. Anything truncated away stays queued and is
    -- retried on a later turn (bounded by max_attempts in confirm_tool_docs).
    M.confirm_tool_docs(ctx, recency, doc_items)
    local recency_cost = estimate(recency)
    -- 5. Inject recency
    _stable_append(chat_buffer, recency, "")
    -- Add handoff or initiation
    if #history == 0 then
        local init_msg = ctx.handoff_memo and
            "[SYSTEM: HANDOFF MEMO]\n" .. ctx.handoff_memo or
            "[SYSTEM: INITIATION]\nReview context and proceed."
        table.insert(chat_buffer, { role = "user", content = init_msg })
    end
    -- Normalize roles for API (some don't like system in the middle)
    for _, msg in ipairs(chat_buffer) do
        local role = msg.role == "system" and "user" or msg.role
        table.insert(messages, { role = role, content = msg.content })
    end
    -- Image injection (OpenAI Format) with deduplication
    local messages, total_image_tokens, img_hashes = images.inject_images_into_messages(ctx, messages) -- [MSV5:image-ack]
    -- Fix for API: if last is assistant, add continuation
    if #messages > 1 and messages[#messages].role == "assistant" then
        table.insert(messages, { role = "user", content = ctx.flow_config.command_flow.continuation_prompt })
    end
    local total_tokens = estimate(system_prompt) + current_cost + recency_cost + manifest_cost + total_image_tokens
    return {
        messages = messages,
        total_tokens = total_tokens,
        system_prompt = system_prompt,
        chat_buffer = chat_buffer,
        pending_image_hashes = img_hashes -- [MSV5:image-ack]
    }
end
-- ============================================================================
-- RECENCY BLOCK
-- ============================================================================
--- Builds the recency block with deduplication against files already present in chat history.
-- @param ctx ContextFlow instance
-- @param already_present_paths optional set of file paths already in chat_buffer (to avoid duplication)
-- @return string recency block content
function M.get_recency_block(ctx, already_present_paths, doc_block)
    already_present_paths = already_present_paths or {}
    local parts = {}
    -- [DOCS-LEDGER] Tool documentation is emitted FIRST. build_context() truncates the recency
    -- string from the END under a tight token budget, so anything placed at the front survives
    -- while optional blocks (reasoning echo, promoted files) are sacrificed instead.
    if doc_block and doc_block ~= "" then
        table.insert(parts, doc_block)
    end
    -- [ENV] Volatile facts (git branch / dirty count), tagged with the turn they were sampled at.
    -- Placed right after the tool docs so it survives truncation-from-end: only the blocks appended
    -- later (reasoning echo, promoted files) are sacrificed under a tight budget. Emitted ONLY when
    -- non-empty -- an unavailable git probe must not produce a line claiming anything about git.
    do
        local ok, line = pcall(env.volatile_line, ctx)
        if ok and type(line) == "string" and line ~= "" then
            table.insert(parts, "<environment_volatile>\n" .. line .. "\n</environment_volatile>")
        end
    end
    -- System state
    if ctx.execution_plan and #ctx.execution_plan > 0 then
        table.insert(parts, "<execution_plan>\n" .. M.get_plan_text(ctx) .. "\n</execution_plan>")
    end
    if #ctx.last_actions > 0 then
        table.insert(parts, "<last_actions>" .. M.get_actions_text(ctx) .. "</last_actions>")
    end
    -- Image summary injection
    local img_summary = images.get_image_summary(ctx)
    if img_summary ~= '' then
        table.insert(parts, '[VISUAL CONTEXT]\n' .. img_summary)
    end
    -- Build set of execution_plan target files for full-content display
    local plan_target_files = {}
    if ctx.execution_plan and #ctx.execution_plan > 0 then
        for _, task in ipairs(ctx.execution_plan) do
            if task.file then
                local rel_path = utils.normalize_path(ctx.config.PROJECT_ROOT, task.file)
                plan_target_files[rel_path] = true
            end
        end
    end
    if ctx.flow_config.storage.include_pinned_in_recency then
        for path,_ in pairs(ctx.pinned_files) do
            -- Skip if already present in chat history (deduplication)
            if already_present_paths[path] then
                -- Skip this file, it's already in history
            -- Skip files requested in the current turn (they will appear via tool output)
            elseif ctx.turn_requested_files[path] then
                -- Skip: file was just read this turn, content coming via tool output
            else
                -- Auto-rehydrate: if file was known before (e.g., after snapshot restore) but not in KB, re-read from disk
                if not ctx.knowledge_base[path] and ctx.file_states[path] then
                    local _full_path = ctx.config.PROJECT_ROOT .. "/" .. path
                    local _rehydrated = utils.read_file_range(_full_path)
                    if _rehydrated then
                        ctx:add_file(path, _rehydrated)
                    end
                end
                if ctx.knowledge_base[path] then
                local content = ctx.knowledge_base[path]
                local is_plan_target = plan_target_files[path]
                -- For files that are BOTH pinned AND in execution_plan: show FULL content
                -- For other pinned files: apply truncation only if promoted
                if not is_plan_target and ctx.promoted_files and ctx.promoted_files[path] then
                    local max_display_len = 200
                    if #content > max_display_len then
                        content = content:sub(1, max_display_len) .. "\n...[TRUNCATED: Full content moved to conversation history]..."
                    end
                end
                -- Plan targets always get full content regardless of promoted status
                table.insert(parts, string.format("<file_context path=\"%s\" status=\"PINNED\">\n%s\n</file_context>",
                    path, content))
            end
            end
        end
    end
    -- [MSV5:reasoning-echo] the agent's OWN previous reasoning: continue, don't re-derive.
    -- Emitted LAST so that when build_context truncates the recency string from the end under a
    -- tight token budget, this optional block is sacrificed before user-pinned file content.
    local rcfg = (ctx.flow_config.context_injection or {}).reasoning_echo or {}
    if rcfg.enabled ~= false and ctx.thoughts and #ctx.thoughts > 0 then
        local max_n = rcfg.max_thoughts or 1
        -- [MSV5:reasoning-echo] cap resolution: nil / false / non-positive => NO per-thought cap,
        -- the thought is replayed verbatim. A positive number still truncates via utf8_safe_truncate.
        -- NOTE: context/config.lua ships max_chars = 1500 and deep_merge keeps it, so reaching this
        -- branch requires an explicit opt-out (max_chars = false / 0) or a programmatically built rcfg.
        local raw_c = rcfg.max_chars
        local max_c = (type(raw_c) == "number" and raw_c > 0) and raw_c or nil
        local max_age = rcfg.max_turn_age or 3
        local picked = {}
        for i = #ctx.thoughts, 1, -1 do
            local th = ctx.thoughts[i]
            local fresh = (not th.turn) or (not ctx.current_turn) or (ctx.current_turn - th.turn <= max_age)
            local mine = (not th.agent) or (th.agent == ctx._current_agent)
            if th.content and fresh and mine then
                local c = th.content
                if max_c and #c > max_c then c = utils.utf8_safe_truncate(c, max_c) .. "...[truncated]" end
                table.insert(picked, 1, string.format("(turn %s) %s", tostring(th.turn or "?"), c))
                if #picked >= max_n then break end
            end
        end
        if #picked > 0 then
            table.insert(parts, "<your_previous_reasoning>\n"
                .. "This is YOUR OWN analysis from the previous turn. It is already done: do NOT repeat it, "
                .. "do NOT re-derive it from scratch. Continue from these conclusions and act on the next step.\n"
                .. table.concat(picked, "\n") .. "\n</your_previous_reasoning>")
        end
    end
    return table.concat(parts, "\n")
end
-- ============================================================================
-- [DOCS-LEDGER] Deferred tool documentation delivery
-- ============================================================================
--- Pull queued tool docs out of ctx.tool_docs_pending and render them as one <tool_docs> block.
-- Called at the START of context assembly so the result can be placed first in the recency block.
-- Does NOT mutate the ledger: delivery is only confirmed by M.confirm_tool_docs() once we know the
-- text survived truncation.
-- @return string block ("" when nothing to deliver)
-- @return table  items = { { tool, agent, rec } } for the confirm step
function M.collect_tool_docs(ctx, agent_name, agent_cfg)
    local icfg = ((ctx.flow_config or {}).context_injection or {})
    local dcfg = icfg.tool_docs or {}
    if dcfg.enabled == false then return "", {} end
    local pending = rawget(ctx, "tool_docs_pending")
    if type(pending) ~= "table" or #pending == 0 then return "", {} end
    local max_n = (type(dcfg.max_docs_per_turn) == "number" and dcfg.max_docs_per_turn > 0) and dcfg.max_docs_per_turn or 4
    local max_chars = (type(dcfg.max_doc_chars) == "number" and dcfg.max_doc_chars > 0) and dcfg.max_doc_chars or 6000
    local max_pending = (type(dcfg.max_pending) == "number" and dcfg.max_pending > 0) and dcfg.max_pending or 8
    -- Overflow guard: drop the OLDEST queued docs so the queue can never grow unbounded.
    while #pending > max_pending do
        table.remove(pending, 1)
    end
    local blocks, items = {}, {}
    for i = 1, #pending do
        local rec = pending[i]
        if type(rec) == "table" and type(rec.doc) == "string" and rec.doc ~= "" then
            local doc = rec.doc
            if #doc > max_chars then
                doc = utils.utf8_safe_truncate(doc, max_chars) .. "\n...[DOC TRUNCATED: budget reached]"
            end
            blocks[#blocks + 1] = doc
            items[#items + 1] = { tool = rec.tool, agent = rec.agent, turn = rec.turn, rec = rec }
            if #items >= max_n then break end
        end
    end
    if #items == 0 then return "", {} end
    local block = "<tool_docs_pending>\n"
        .. "Documentation for the tool(s) you just invoked. It was withheld from the tool output so the\n"
        .. "payload stayed intact. Follow these rules exactly.\n"
        .. table.concat(blocks, "\n")
        .. "\n</tool_docs_pending>"
    return block, items
end
--- Resolve the agent name used as the ledger key for the context currently being built.
-- NOTE: must be declared BEFORE confirm_tool_docs — Lua resolves locals lexically at compile time,
-- so a later `local function` would leave this call bound to a nil global.
local function agent_name_of(ctx)
    return rawget(ctx, "_current_agent") or "_default"
end
--- Mark collected docs as delivered — but ONLY if their text is present in the final prompt.
-- Confirmed entries are removed from the queue and flagged in the per-agent ledger so they are
-- never re-queued. Unconfirmed entries stay queued (bounded retries) for a later turn.
function M.confirm_tool_docs(ctx, recency, items)
    if type(items) ~= "table" or #items == 0 then return end
    local tr = require("tool_registry")
    local pending = rawget(ctx, "tool_docs_pending")
    if type(pending) ~= "table" then pending = {} end
    local max_attempts = 3
    local confirmed = {}
    for _, item in ipairs(items) do
        local doc = item.rec and item.rec.doc
        -- Verify the doc really made it into the assembled prompt (marker + tool name).
        local survived = false
        if doc and type(recency) == "string" then
            local marker = '<tool_docs name="' .. tostring(item.tool) .. '"'
            survived = recency:find(marker, 1, true) ~= nil
        end
        if survived then
            confirmed[#confirmed + 1] = item.tool
            for i = #pending, 1, -1 do
                if pending[i] == item.rec then table.remove(pending, i) end
            end
        else
            -- Truncated away: keep queued but count the attempt so we cannot loop forever.
            if item.rec then
                item.rec.attempts = (item.rec.attempts or 0) + 1
                if item.rec.attempts >= max_attempts then
                    for i = #pending, 1, -1 do
                        if pending[i] == item.rec then table.remove(pending, i) end
                    end
                    confirmed[#confirmed + 1] = item.tool -- give up, stop re-queueing
                end
            end
        end
    end
    if #confirmed > 0 and type(tr.confirm_docs_delivered) == "function" then
        local ok, err = pcall(tr.confirm_docs_delivered, ctx, agent_name_of(ctx), confirmed)
        if not ok then require("logger").warn("[DOCS-LEDGER] confirm_docs_delivered failed: " .. tostring(err)) end
    end
end
--- [DOCS-LEDGER] Re-inject docs whose delivery was destroyed by history compaction/eviction.
-- The sliding window and token-budget passes evict history messages without consulting the doc
-- ledger, so a tool's documentation can silently vanish after it was marked delivered. This scan
-- compares the ledger against what is actually still present in history and re-queues anything lost.
-- @return number of entries re-queued
function M.recheck_doc_eviction(ctx)
    local per_agent = rawget(ctx, "_tools_first_call_seen")
    if type(per_agent) ~= "table" then return 0 end
    -- Build the set of tools whose <tool_docs> block is still visible anywhere in history.
    local present = {}
    for _, msgs in pairs(ctx.history or {}) do
        for _, m in ipairs(msgs or {}) do
            local c = m and m.content
            if type(c) == "string" and c:find("<tool_docs", 1, true) then
                for name in c:gmatch('<tool_docs name="([^"]+)"') do present[name] = true end
            end
        end
    end
    local requeued = 0
    for _, seen in pairs(per_agent) do
        if type(seen) == "table" then
            for tool, entry in pairs(seen) do
                if type(entry) == "table" and entry.delivered and not present[tool] then
                    entry.delivered = false
                    entry.queued = true
                    entry.recheck_turn = rawget(ctx, "current_turn")
                    requeued = requeued + 1
                end
            end
        end
    end
    return requeued
end
-- ============================================================================
-- SEARCH DIGEST
-- ============================================================================
function M.get_search_digest(ctx, max_tokens)
    local div = ctx.flow_config.token_estimation.chars_per_token
    local buf = {"\n=== SEARCH DIGEST ==="}
    local tokens = 0
    for q, res in pairs(ctx.search_history) do
        table.insert(buf, "--- Query: " .. q .. " ---")
        for line in res:gmatch("[^\r\n]+") do
            local clean = line:match("[:-]%d+[:-]%s*(.+)$") or line
            clean = clean:gsub("^%s+", ""):gsub("%s+", " ")
            if clean ~= "" then
                table.insert(buf, clean)
                tokens = tokens + math.ceil(#clean / div)
                if tokens >= max_tokens then
                    table.insert(buf, "... [TRUNCATED] ...")
                    return table.concat(buf, "\n")
                end
            end
        end
    end
    return table.concat(buf, "\n")
end
-- ============================================================================
-- SYSTEM PROMPT
-- ============================================================================
function M.get_system_prompt(ctx, agent_cfg)
    local prompt_text = M.load_prompt(ctx, agent_cfg.prompt_file)
    local tools_manifest = require("tool_registry").generate_tool_manifest(agent_cfg.allowed_tools, agent_cfg)
    -- [FIX4] Publish the manifest for build_context() to reuse in the same turn.
    ctx._last_manifest = tools_manifest
    local directives = M.get_engine_directives(ctx, agent_cfg)
    -- [ENV] Environment section sits between the engine directives and the tool manifest.
    -- When render() yields nil/"" (no facts available, or any probe failure) NOTHING is inserted:
    -- we never emit a placeholder or a guessed value.
    local env_block = nil
    do
        local ok, block = pcall(env.render, ctx)
        if ok and type(block) == "string" and block ~= "" then env_block = block end
    end
    return prompt_text .. "\n" .. directives
        .. (env_block and ("\n" .. env_block) or "")
        .. "\n" .. tools_manifest
end
-- ============================================================================
-- ENGINE DIRECTIVES
-- ============================================================================
function M.get_engine_directives(ctx, agent_cfg)
    local has_delegate = false
    local has_complete = false
    for _, t in ipairs(agent_cfg.allowed_tools or {}) do
        if t == "delegate_plan" or t == "*" then has_delegate = true end
        if t == "task_complete" or t == "*" then has_complete = true end
    end
    local rule = has_delegate and has_complete and "Use `task_complete` to advance." or
                 has_delegate and "Use `delegate_plan` to advance." or
                 has_complete and "Use `task_complete` to finish." or "Analyze and respond."
    local multi_stage_note = ""
    if agent_cfg.use_selective_multi_stage and agent_cfg.multi_stage_tools and #agent_cfg.multi_stage_tools > 0 then
        local tool_list = table.concat(agent_cfg.multi_stage_tools, ", ")
        multi_stage_note = string.format("\n3. MULTI-STAGE: Tools [%s] go through Intent->Generate->Review. Others execute directly.", tool_list)
    end
    -- MCP progressive reveal hint (only if mcp_* tools are in allowed set)
    local has_mcp = false
    for _, t in ipairs(agent_cfg.allowed_tools or {}) do
        if t:sub(1, 4) == 'mcp_' then has_mcp = true; break end
    end
    local mcp_note = ''
    if has_mcp then
        local mcp_num = multi_stage_note ~= '' and 4 or 3
        mcp_note = string.format('\n%d. MCP TOOLS: Call mcp_<server> bare to list commands. Call mcp_<server>_<cmd> bare for full docs.', mcp_num)
    end
    return string.format("\n=== ENGINE ===\n1. PIPELINE: %s\n2. ONE COMMAND PER TURN.%s%s", rule, multi_stage_note, mcp_note)
end
-- ============================================================================
-- LOAD PROMPT
-- ============================================================================
function M.load_prompt(ctx, path)
    if not path then return "You are an AI assistant." end
    local paths = {}
    -- Support absolute paths: try directly first
    if path:sub(1, 1) == "/" then
        table.insert(paths, path)
    end
    table.insert(paths, ctx.config.PROJECT_ROOT .. "/.e-va-conf/" .. path)
    table.insert(paths, ctx.config.PROJECT_ROOT .. "/" .. path)
    local agent_home = os.getenv("AGENT_HOME")
    if agent_home then table.insert(paths, agent_home .. "/" .. path) end
    for _, p in ipairs(paths) do
        local c = utils.read_file_range(p)
        if c then return c end
    end
    return "You are an AI assistant."
end
-- ============================================================================
-- PLAN TEXT
-- ============================================================================
function M.get_plan_text(ctx)
    if not ctx.execution_plan or #ctx.execution_plan == 0 then return "" end
    local parts = {}
    for i, task in ipairs(ctx.execution_plan) do
        local mark = (i < ctx.current_task_index) and "[x]" or (i == ctx.current_task_index) and "[>]" or "[ ]"
        table.insert(parts, string.format("%s Step %d: %s -> %s", mark, i, tostring(task.file or "?"), tostring(task.instruction or "?")))
    end
    return table.concat(parts, "\n")
end
-- ============================================================================
-- ACTIONS TEXT
-- ============================================================================
function M.get_actions_text(ctx)
    if #ctx.last_actions == 0 then return "" end
    local parts = {"\n=== LAST ACTIONS ==="}
    for _, a in ipairs(ctx.last_actions) do
        table.insert(parts, string.format("- %s: %s", a.type, a.summary))
    end
    return table.concat(parts, "\n")
end
-- ============================================================================
-- FILE CONTEXT
-- ============================================================================
function M.get_file_context(ctx, file_info)
    local content = ctx.knowledge_base[file_info.path]
    if not content then return "" end
    local raw_lines = utils.read_lines_raw(content)
    local content_display = table.concat(raw_lines, "\n")
    local indented_content = content_display
    local status = "READ_ONLY"
    if file_info.is_target then status = "TARGET"
    elseif file_info.is_pinned then status = "PINNED"
    elseif file_info.is_modified then status = "RECENTLY_MODIFIED" end
    return string.format("\n<file_context path=\"%s\" status=\"%s\">\n\n%s\n\n</file_context>\n",
        file_info.path, status, indented_content)
end
-- ============================================================================
-- MEMORY BLOCK
-- ============================================================================
function M.get_memory_block(ctx, max_tokens)
    max_tokens = max_tokens or 10000
    local current_tokens = 0
    local memory_parts = {}
    if next(ctx.pinned_files) then
        local pinned_parts = {"\n=== PINNED FILES ==="}
        for path, _ in pairs(ctx.pinned_files) do
            table.insert(pinned_parts, string.format("- %s", path))
        end
        local pinned_text = table.concat(pinned_parts, "\n")
        local cost = ctx:estimate_tokens(pinned_text)
        if current_tokens + cost < max_tokens then table.insert(memory_parts, pinned_text); current_tokens = current_tokens + cost end
    end
    local changes_text = M.get_changes_summary(ctx)
    local cost = ctx:estimate_tokens(changes_text)
    if current_tokens + cost < max_tokens then table.insert(memory_parts, changes_text); current_tokens = current_tokens + cost end
    local insights_text = M.get_insights_summary(ctx)
    cost = ctx:estimate_tokens(insights_text)
    if current_tokens + cost < max_tokens then table.insert(memory_parts, insights_text); current_tokens = current_tokens + cost end
    return table.concat(memory_parts, "\n")
end
-- ============================================================================
-- REPORT
-- ============================================================================
function M.get_report(ctx, agent_name)
    local search_summary = ""
    local count = 0
    for _,_ in pairs(ctx.search_history) do count = count + 1 end
    if count > 0 then search_summary = string.format("\n## SEARCH HISTORY\n(Cached %d queries)\n", count) end
    local tree_content = ctx.file_tree or "(empty)"
    if #tree_content > 30000 then
        tree_content = tree_content:sub(1, 30000) .. "\n... [TREE TRUNCATED - USE ||| COMMAND |||\nexplore_tree:path:depth\n||| END_COMMAND ||| TO NAVIGATE]"
    end
    local tree_block = string.format("## PROJECT STRUCTURE (Current View)\n```text\n%s\n```\n", tree_content)
    return string.format("# PROJECT CONTEXT\nRoot: %s\n---\n%s%s", ctx.flow_config.PROJECT_ROOT, tree_block, search_summary)
end
-- ============================================================================
-- SYSTEM STATE XML
-- ============================================================================
function M.build_system_state_xml(ctx)
    local parts = {"<system_state>"}
    if ctx.task_summary and ctx.task_summary ~= "" then
        table.insert(parts, "  <task_summary>" .. ctx.task_summary .. "  </task_summary>")
    end
    if ctx.execution_plan and #ctx.execution_plan > 0 then
        table.insert(parts, "  <execution_plan>" .. M.get_plan_text(ctx) .. "  </execution_plan>")
    end
    if #ctx.last_actions > 0 then
        table.insert(parts, "  <last_actions>" .. M.get_actions_text(ctx) .. "  </last_actions>")
    end
    table.insert(parts, "</system_state>")
    return table.concat(parts, "\n")
end
-- ============================================================================
-- RECENCY TOOL OUTPUTS
-- ============================================================================
function M.get_recency_tool_outputs(ctx)
    if not ctx.recent_tool_outputs or #ctx.recent_tool_outputs == 0 then return "" end
    local parts = {"\n<recent_tool_outputs>"}
    for _, tool_out in ipairs(ctx.recent_tool_outputs) do
        table.insert(parts, string.format("\n  <tool_output name=\"%s\">\n%s\n  </tool_output>", tool_out.tool, (tool_out.output or "")))
    end
    table.insert(parts, "\n</recent_tool_outputs>")
    return table.concat(parts)
end
-- ============================================================================
-- IMAGE CONTENT PARTS
-- ============================================================================
function M.get_image_content_parts(ctx)
    if not ctx.images or #ctx.images == 0 then return {} end
    local parts = {}
    for _, img in ipairs(ctx.images) do
        table.insert(parts, { type = "image_url", image_url = { url = "data:" .. img.mime_type .. ";base64," .. img.base64_data } })
    end
    return parts
end
-- ============================================================================
-- CHANGES SUMMARY
-- ============================================================================
function M.get_changes_summary(ctx)
    local parts = {"\n=== CHANGES SUMMARY ==="}
    for path, state in pairs(ctx.file_states) do
        if state == "MODIFIED" or state == "CREATED" or state == "RECENTLY_MODIFIED" then -- [MSV6:state-vocab]
            table.insert(parts, string.format("- %s: modified", path))
        end
    end
    return table.concat(parts, "\n")
end
-- ============================================================================
-- INSIGHTS SUMMARY
-- ============================================================================
function M.get_insights_summary(ctx)
    if not next(ctx.search_history) then return "" end
    local parts = {"\n=== SEARCH INSIGHTS ==="}
    for query, result in pairs(ctx.search_history) do
        local lines = {}
        for line in result:gmatch("[^\r\n]+") do
            local pure = line:match("[:-]%d+[:-]%s*(.+)$") or line
            local compressed = pure:gsub("^%s+", ""):gsub("%s+", " ")
            if compressed ~= "" then table.insert(lines, compressed) end
        end
        table.insert(parts, string.format("- %s: %s", query, table.concat(lines, "; ")))
    end
    return table.concat(parts, "\n")
end
return M