-- context/handoff.lua
-- Handoff/stage transition extracted from context_flow.lua.
-- All functions take ctx (the context_flow instance) as the first argument.
local M = {}
local utils = require("utils")
local manager = require("context.manager")
local builder = require("context.builder")
local json = require("JSON")
-- ============================================================================
-- GENERATE HANDOFF MEMO
-- ============================================================================
function M.generate_handoff_memo(ctx, agent_name, agent_cfg)
    local cfg = ctx.config.HANDOFF or {}
    -- Fallbacks mirror the defaults declared in config.lua so behaviour is identical
    -- whether or not the caller supplied a HANDOFF table.
    local sections = cfg.memo_sections or { "execution_plan", "decisions", "files_modified", "remaining_tasks", "pinned_files" }
    local max_tokens = cfg.max_memo_tokens or 12000
    local fe = ctx.flow_config and ctx.flow_config.token_estimation
    local div = (fe and fe.chars_per_token) or 4
    local parts = {}
    local tokens = 0
    table.insert(parts, string.format("<handoff_memo agent=\"%s\">", agent_name))
    -- Preserve rich memo set by tools (e.g. delegate_plan) before structural sections overwrite it
    if ctx.handoff_memo and ctx.handoff_memo ~= "" then
        table.insert(parts, "<architect_instructions>" .. ctx.handoff_memo .. "</architect_instructions>")
        tokens = tokens + math.ceil(#ctx.handoff_memo / div)
    end
    for _, sec in ipairs(sections) do
        local parts_before = #parts
        if sec == "execution_plan" then
            local plan_text = builder.get_plan_text(ctx)
            if plan_text ~= "" then
                table.insert(parts, "<execution_plan>" .. plan_text .. "</execution_plan>")
            end
        elseif sec == "decisions" or sec == "last_actions" then
            local actions_text = builder.get_actions_text(ctx)
            if actions_text ~= "" then
                table.insert(parts, "<decisions>" .. actions_text .. "</decisions>")
            end
        elseif sec == "files_modified" then
            local modified = {}
            for path, state in pairs(ctx.file_states) do
                if state == "MODIFIED" or state == "CREATED" then
                    table.insert(modified, path)
                end
            end
            if #modified > 0 then
                table.insert(parts, "<files_modified>" .. table.concat(modified, ", ") .. "</files_modified>")
            end
        elseif sec == "remaining_tasks" then
            if ctx.execution_plan and #ctx.execution_plan > 0 then
                local remaining = {}
                for i = ctx.current_task_index, #ctx.execution_plan do
                    table.insert(remaining, string.format("Step %d: %s -> %s", i, ctx.execution_plan[i].file, ctx.execution_plan[i].instruction))
                end
                if #remaining > 0 then
                    table.insert(parts, "<remaining_tasks>" .. table.concat(remaining, "\n") .. "</remaining_tasks>")
                end
            end
        elseif sec == "knowledge_base_keys" then
            local keys = {}
            for path, _ in pairs(ctx.knowledge_base) do
                table.insert(keys, path)
            end
            if #keys > 0 then
                table.insert(parts, "<knowledge_base_keys>" .. table.concat(keys, ", ") .. "</knowledge_base_keys>")
            end
        elseif sec == "pinned_files" then
            local pins = {}
            for path, _ in pairs(ctx.pinned_files) do
                table.insert(pins, path)
            end
            if #pins > 0 then
                table.insert(parts, "<pinned_files>" .. table.concat(pins, ", ") .. "</pinned_files>")
            end
        elseif sec == "agent_summary" then
            table.insert(parts, "<agent_summary>[PROMPT: Please summarize your work in this stage]</agent_summary>")
        end
        -- Count tokens of the content THIS iteration actually added.
        -- Previously parts[#parts] was counted unconditionally, which double-counted
        -- the previous section whenever the current one produced no output.
        for i = parts_before + 1, #parts do
            tokens = tokens + math.ceil(#parts[i] / div)
        end
        if tokens >= max_tokens then break end
    end
    -- Add structured JSON handoff payload
    local json_payload = {
        from_agent = agent_name,
        execution_plan = {},
        current_task_index = ctx.current_task_index or 1,
        files_modified = {},
        pinned_files = {},
        knowledge_base_count = 0,
        errors_encountered = {},
        decisions = {},
        last_actions = {},
        remaining_tasks = 0
    }
    -- Execution plan
    if ctx.execution_plan and #ctx.execution_plan > 0 then
        for i, task in ipairs(ctx.execution_plan) do
            local status = "pending"
            if i < ctx.current_task_index then status = "done"
            elseif i == ctx.current_task_index then status = "active" end
            table.insert(json_payload.execution_plan, {
                step = i,
                file = tostring(task.file or "?"),
                instruction = tostring(task.instruction or "?"),
                status = status
            })
        end
        json_payload.remaining_tasks = #ctx.execution_plan - ctx.current_task_index + 1
    end
    -- Files modified
    for path, state in pairs(ctx.file_states) do
        if state == "MODIFIED" or state == "CREATED" then
            table.insert(json_payload.files_modified, { path = path, state = state })
        end
    end
    -- Pinned files
    for path, _ in pairs(ctx.pinned_files) do
        table.insert(json_payload.pinned_files, path)
    end
    -- Knowledge base count
    local kb_count = 0
    for _, _ in pairs(ctx.knowledge_base) do kb_count = kb_count + 1 end
    json_payload.knowledge_base_count = kb_count
    -- Last actions
    for _, a in ipairs(ctx.last_actions) do
        table.insert(json_payload.last_actions, { type = a.type, summary = a.summary })
    end
    -- Decisions from last_actions
    for _, a in ipairs(ctx.last_actions) do
        if a.type == "DECISION" then
            table.insert(json_payload.decisions, a.summary)
        end
    end
    -- Errors from recent tool outputs
    for _, tool_out in ipairs(ctx.recent_tool_outputs) do
        if tool_out.output and (tool_out.output:match("[Ee][Rr][Rr][Oo][Rr]") or tool_out.output:match("[Ff][Aa][Ii][Ll][Ee][Dd]")) then
            table.insert(json_payload.errors_encountered, {
                message = tool_out.output:sub(1, 200),
                tool = tool_out.tool
            })
        end
    end
    local json_str = json:encode(json_payload)
    table.insert(parts, "<handoff_json>" .. json_str .. "</handoff_json>")
    table.insert(parts, "</handoff_memo>")
    return table.concat(parts, "\n")
end
-- ============================================================================
-- CLEAR HISTORY FOR STAGE
-- ============================================================================
function M.clear_history_for_stage(ctx, strategy)
    if strategy == "none" or strategy == nil then return end
    local handoff_cfg = ctx.config.HANDOFF or {}
    -- pass_recent_tool_outputs = false (the default) means transient tool output is
    -- discarded together with the history it belonged to.
    local keep_tool_outputs = handoff_cfg.pass_recent_tool_outputs and true or false
    if strategy == "full" then
        ctx.history = {}
        ctx.thoughts = {}
        ctx.last_actions = {}
        if not keep_tool_outputs then ctx.recent_tool_outputs = {} end
        ctx.turn_requested_files = {}
    elseif strategy == "per_stage" then
        local keep_count = 10
        for agent_name, msgs in pairs(ctx.history) do
            if #msgs > keep_count then
                local new_hist = {}
                for i = #msgs - keep_count + 1, #msgs do
                    table.insert(new_hist, msgs[i])
                end
                ctx.history[agent_name] = new_hist
            end
        end
        ctx.thoughts = {}
        if not keep_tool_outputs then ctx.recent_tool_outputs = {} end
        ctx.turn_requested_files = {}
    elseif strategy == "smart" then
        local keep_count = 10
        for agent_name, msgs in pairs(ctx.history) do
            if #msgs <= keep_count then
                -- Nothing to summarize, skip this agent
            else
                -- Identify messages that will be removed (oldest beyond keep_count)
                local removed_msgs = {}
                for i = 1, #msgs - keep_count do
                    table.insert(removed_msgs, msgs[i])
                end
                -- Find and preserve the task anchor (first user message starting with 'TASK:')
                local task_anchor = nil
                if handoff_cfg.preserve_task_anchor ~= false then
                    for _, msg in ipairs(removed_msgs) do
                        if msg.role == "user" and msg.content and msg.content:match("^TASK:") then
                            task_anchor = msg
                            break
                        end
                    end
                end
                -- Filter out task anchor from removed messages before summarizing
                local msgs_to_summarize = {}
                for _, msg in ipairs(removed_msgs) do
                    if msg ~= task_anchor then
                        table.insert(msgs_to_summarize, msg)
                    end
                end
                -- Deterministic summarization (no LLM call)
                local summary_text = ""
                if #msgs_to_summarize > 0 then
                    local parts = {}
                    for _, msg in ipairs(msgs_to_summarize) do
                        local first_line = (msg.content or ""):match("^(.-)\n") or (msg.content or ""):sub(1, 80)
                        table.insert(parts, string.format("[%s] %s", msg.role or "?", first_line:sub(1, 80)))
                    end
                    summary_text = "[HISTORY SUMMARY: " .. #msgs_to_summarize .. " messages removed]\n" .. table.concat(parts, "\n")
                end
                -- Build the new history: task anchor (if found) + summary + kept messages
                local new_hist = {}
                -- Inject task anchor first if it exists
                if task_anchor then
                    table.insert(new_hist, task_anchor)
                end
                -- Inject summary as a system message
                if #summary_text > 0 then
                    table.insert(new_hist, {
                        role = "system",
                        content = string.format("[CONTEXT SUMMARY: Summarized from %d removed messages]\n%s", #removed_msgs, summary_text)
                    })
                end
                -- Append the kept (most recent) messages
                for i = #msgs - keep_count + 1, #msgs do
                    table.insert(new_hist, msgs[i])
                end
                ctx.history[agent_name] = new_hist
            end
        end
        ctx.thoughts = {}
        if not keep_tool_outputs then ctx.recent_tool_outputs = {} end
        ctx.turn_requested_files = {}
    end
end
-- ============================================================================
-- SET HANDOFF MEMO
-- ============================================================================
function M.set_handoff_memo(ctx, memo)
    ctx.handoff_memo = memo
end
-- ============================================================================
-- SYNC FILES
-- ============================================================================
function M.sync_files(ctx)
    local updated_files = {}
    local root = ctx.config.PROJECT_ROOT or "."
    for path, old_content in pairs(ctx.knowledge_base) do
        local full_path = root .. "/" .. path
        local new_content = utils.read_file_range(full_path)
        if new_content and new_content ~= old_content then
            ctx.knowledge_base[path] = new_content
            table.insert(updated_files, path)
        end
    end
    return updated_files
end
-- ============================================================================
-- GET HANDOFF FILES
-- ============================================================================
function M.get_handoff_files(ctx)
    local files_to_pass = {}
    local handoff_cfg = ctx.config.HANDOFF or {}
    local max_files = handoff_cfg.max_knowledge_base_files or 100
    -- 1. Files from plan (priority)
    if ctx.execution_plan then
        for _, task in ipairs(ctx.execution_plan) do
            if task.file then
                local rel_path = utils.normalize_path(ctx.config.PROJECT_ROOT, task.file)
                if ctx.knowledge_base[rel_path] then
                    files_to_pass[rel_path] = true
                end
            end
        end
    end
    -- 2. Pinned files
    if ctx.config.HANDOFF.pass_pinned_files then
        for path, _ in pairs(ctx.pinned_files) do
            if ctx.knowledge_base[path] then
                files_to_pass[path] = true
            end
        end
    end
    -- 3. Requested files
    if ctx.config.HANDOFF.pass_requested_files then
        for path, _ in pairs(ctx.turn_requested_files) do
            if ctx.knowledge_base[path] then
                files_to_pass[path] = true
            end
        end
    end
    -- 4. Remaining knowledge base files (if needed)
    if ctx.config.HANDOFF.pass_knowledge_base then
        local count = 0
        for _ in pairs(files_to_pass) do count = count + 1 end
        for path, _ in pairs(ctx.knowledge_base) do
            if not files_to_pass[path] then
                files_to_pass[path] = true
                count = count + 1
                if count >= max_files then break end
            end
        end
    end
    return files_to_pass
end
-- ============================================================================
-- INJECT HANDOFF FILES
-- ============================================================================
function M.inject_handoff_files(ctx, agent_name)
    local files_to_pass = M.get_handoff_files(ctx)
    if not next(files_to_pass) then return end
    local parts = {}
    local hist = manager.get_history(ctx, agent_name)
    local handoff_cfg = ctx.config.HANDOFF or {}
    local lazy_mode = handoff_cfg.lazy_mode or false
    local max_handoff_file_size = handoff_cfg.max_handoff_file_size or 50000
    -- Build set of execution_plan target files for prioritization
    local plan_target_files = {}
    if ctx.execution_plan and #ctx.execution_plan > 0 then
        for _, task in ipairs(ctx.execution_plan) do
            if task.file then
                local rel_path = utils.normalize_path(ctx.config.PROJECT_ROOT, task.file)
                plan_target_files[rel_path] = true
            end
        end
    end
    -- PINNED_TARGETS list for the summary section
    local pinned_targets = {}
    -- LAZY_FILES list for lazy-mode summary
    local lazy_files = {}
    -- Helper: check if file is already in history
    local function is_in_history(path)
        local tag_pattern = "<file_context path=\"" .. path .. "\""
        for _, msg in ipairs(hist) do
            if msg.content and string.find(msg.content, tag_pattern, 1, true) then
                return true
            end
        end
        return false
    end
    -- Helper: determine if a file should be injected lazily (metadata only)
    local function should_be_lazy(path, content)
        -- Plan targets are NEVER lazy (always full content)
        if plan_target_files[path] then return false end
        -- Files exceeding max_handoff_file_size are always lazy
        if #content > max_handoff_file_size then return true end
        -- If lazy_mode is enabled, non-plan files are lazy
        if lazy_mode then return true end
        return false
    end
    -- Helper: determine status
    local function get_status(path)
        if ctx.pinned_files[path] then return "PINNED"
        elseif ctx.file_states[path] == "MODIFIED" or ctx.file_states[path] == "CREATED" or ctx.file_states[path] == "RECENTLY_MODIFIED" then return ctx.file_states[path] end -- [MSV6:state-vocab]
        return "READ_ONLY"
    end
    -- Helper: calculate line count
    local function count_lines(content)
        return select(2, content:gsub("\n", "\n"))
    end
    -- Helper: inject file (either full content or lazy metadata)
    local function inject_file(path, content)
        if is_in_history(path) then return end
        local status = get_status(path)
        local line_count = count_lines(content)
        -- Post-handoff KB eviction: if enabled and file is not a plan target,
        -- remove from knowledge_base to free memory (it's already in agent history)
        local evict = handoff_cfg.evict_from_kb_after_handoff and not plan_target_files[path]
        if should_be_lazy(path, content) then
            -- LAZY MODE: inject only metadata (path, line count, status)
            table.insert(parts, string.format(
                "<handoff_file path=\"%s\" lines=\"%d\" status=\"%s\"/>",
                path, line_count, status
            ))
            table.insert(lazy_files, string.format("%s (%d lines, %s)", path, line_count, status))
        else
            -- FULL MODE: inject complete file content
            table.insert(parts, string.format(
                "<file_context path=\"%s\" status=\"%s\">\n%s\n</file_context>",
                path, status, content
            ))
            -- Pin only full-content files (lazy files don't need pinning).
            -- Plan targets additionally honour the explicit pin_plan_targets knob.
            if not plan_target_files[path] or handoff_cfg.pin_plan_targets ~= false then
                manager.pin_file(ctx, path)
            end
        end
        -- Evict from KB if configured (file is already in agent's history)
        if evict then
            ctx.knowledge_base[path] = nil
        end
        -- Track pinned targets for summary
        if plan_target_files[path] then
            table.insert(pinned_targets, string.format("%s (%d lines)", path, line_count))
        end
    end
    -- PHASE 1: Inject execution_plan target files FIRST (highest priority)
    for path, _ in pairs(files_to_pass) do
        if plan_target_files[path] and ctx.knowledge_base[path] then
            inject_file(path, ctx.knowledge_base[path])
        end
    end
    -- PHASE 2: Inject remaining files (pinned, requested, knowledge_base)
    for path, _ in pairs(files_to_pass) do
        if not plan_target_files[path] and ctx.knowledge_base[path] then
            inject_file(path, ctx.knowledge_base[path])
        end
    end
    if #parts > 0 or ctx.handoff_memo then
        -- Prepend handoff memo so it's always visible to the next stage
        local block_prefix = ""
        if ctx.handoff_memo then
            block_prefix = "[HANDOFF MEMO FROM PREVIOUS STAGE]\n" .. ctx.handoff_memo .. "\n\n"
        end
        -- Build PINNED_TARGETS summary section
        local pinned_targets_section = ""
        if #pinned_targets > 0 then
            pinned_targets_section = "\n<PINNED_TARGETS>\nThe following execution plan target files are pinned and fully loaded:\n"
            for _, pt in ipairs(pinned_targets) do
                pinned_targets_section = pinned_targets_section .. "  - " .. pt .. "\n"
            end
            pinned_targets_section = pinned_targets_section .. "</PINNED_TARGETS>"
        end
        -- Build LAZY_FILES summary section
        local lazy_files_section = ""
        if #lazy_files > 0 then
            lazy_files_section = "\n<LAZY_HANDOFF_FILES>\nThe following files are available but NOT fully loaded. Use read_file to load their content on demand:\n"
            for _, lf in ipairs(lazy_files) do
                lazy_files_section = lazy_files_section .. "  - " .. lf .. "\n"
            end
            lazy_files_section = lazy_files_section .. "</LAZY_HANDOFF_FILES>"
        end
        local block = block_prefix .. "\n[HANDOFF CONTEXT - Files from previous stage]\n" .. table.concat(parts, "\n\n") .. pinned_targets_section .. lazy_files_section
        manager.add_message(ctx, agent_name, "user", block)
    end
end
return M