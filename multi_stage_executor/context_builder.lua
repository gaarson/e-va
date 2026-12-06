local utils = require("utils")
local registry = require("tool_registry")
local parsers = require("multi_stage_executor.parsers")
local prompts = require("multi_stage_executor.prompts")

-- ============================================================================
-- [MSV2:context-extract] Generate-stage context assembly, extracted verbatim
-- from multi_stage_executor/executor.lua (M:build_generate_system_context).
-- PURE STRUCTURAL REFACTOR: behavior is byte-identical to the original.
-- `host` is the executor instance; all state lives on host fields.
-- ============================================================================

local M = {}

-- [MSV5:hook-hardening] resolve tool.manifest.generate_hint (string or function)
-- safely. Returns "" when absent or when the hook errors. Shared by both
-- branches of build_generate_system_context so the pcall hardening cannot drift.
local function resolve_tool_hint(tool)
    if not (tool and tool.manifest) then return "" end
    if type(tool.manifest.generate_hint) == "function" then
        local hok, hout = pcall(tool.manifest.generate_hint) -- [MSV5:hook-hardening]
        return (hok and type(hout) == "string") and hout or ""
    elseif tool.manifest.generate_hint then
        return tool.manifest.generate_hint
    end
    return ""
end

function M.build_generate_system_context(host)
    local self = host -- local alias keeps the extracted body byte-identical
    local tool_name = self.intent and self.intent.TOOL or ""
    local tool = registry.tools[tool_name]
    -- [MSV2:build-context-hook] tool-specific ground truth (files OR live observations)
    local ms = tool and tool.manifest and tool.manifest.ms
    if ms and type(ms.build_context) == "function" then
        local ok, custom = pcall(ms.build_context, self.ctx, self.intent or {})
        if ok and type(custom) == "string" and custom ~= "" then
            local hint0 = resolve_tool_hint(tool) -- [MSV5:hook-hardening]
            return parsers.render(self.prompts.generate_system or prompts.DEFAULT_GENERATE_SYSTEM, {
                context_block = "\n" .. custom,
                tool_specific_hint = hint0 ~= "" and ("\n" .. hint0) or "",
            })
        end
    end
    local tool_hint = resolve_tool_hint(tool) -- [MSV5:hook-hardening]
    local hint_block = ""
    if tool_hint ~= "" then
        hint_block = "\n\n" .. tool_hint
    end
    -- Normalize file_path for KB key comparison
    local norm_file_path = self.file_path or ''
    if norm_file_path ~= '' and self.ctx and self.ctx.config and self.ctx.config.PROJECT_ROOT then
        norm_file_path = utils.normalize_path(self.ctx.config.PROJECT_ROOT, norm_file_path)
    end
    -- Determine file block status attribute (revision iterations mark previous state)
    local file_status_attr = ''
    if self.iteration > 1 then
        file_status_attr = ' status="CURRENT_STATE_AFTER_PREVIOUS_ATTEMPT"'
    end
    -- Build context block from knowledge_base (relevant source files)
    local context_block = ''
    local max_context_chars = self.max_context_chars
    local collected = {}
    local total_len = 0
    -- [MSV4:diff-revision] on revisions send a diff instead of the full file when shorter
    local function maybe_diff(path, fc)
        self._ctx_snapshot = self._ctx_snapshot or {}
        local prev = self._ctx_snapshot[path]
        local out = fc
        if self.iteration > 1 and prev and prev ~= fc then
            local okd, d = pcall(utils.compute_diff, prev, fc, path, path)
            if okd and type(d) == "string" and #d < #fc then out = d end
        end
        self._ctx_snapshot[path] = fc
        return out
    end
    if self.ctx and self.ctx.knowledge_base then
        local kb = self.ctx.knowledge_base
        local intent_text = self.intent_raw or ''
        local task_text = self.task or ''
        local file_path = norm_file_path
        local sorted_keys = {}
        for path in pairs(kb) do
            sorted_keys[#sorted_keys + 1] = path
        end
        table.sort(sorted_keys)
        for _, path in ipairs(sorted_keys) do
            local file_content = kb[path]
            if total_len < max_context_chars then
                local is_relevant = false
                if intent_text:find(path, 1, true) then
                    is_relevant = true
                elseif task_text:find(path, 1, true) then
                    is_relevant = true
                end
                if file_path ~= '' and path == file_path then
                    is_relevant = true
                end
                if is_relevant then
                    local remaining = max_context_chars - total_len
                    local fc = file_content
                    if #fc > remaining - 50 then
                        fc = fc:sub(1, math.max(remaining - 50, 0)) .. '\n...[truncated]'
                    end
                    fc = maybe_diff(path, fc) -- [MSV4:diff-revision]
                    local block = string.format('<file path="%s"%s>\n%s\n</file>', path, file_status_attr, fc)
                    collected[#collected + 1] = block
                    total_len = total_len + #block
                end
            end
        end
    end
    -- If target file not in KB, try reading from disk
    if self.file_path and self.file_path ~= '' then
        local already_included = false
        for _, block in ipairs(collected) do
            if block:find(norm_file_path, 1, true) then
                already_included = true
                break
            end
        end
        if not already_included and self.ctx and self.ctx.config and self.ctx.config.PROJECT_ROOT then
            local full_path = self.ctx.config.PROJECT_ROOT .. '/' .. norm_file_path
            local f = io.open(full_path, 'r')
            if f then
                local fc = f:read('*a')
                f:close()
                local remaining = max_context_chars - total_len
                if remaining > 100 then
                    if #fc > remaining - 50 then
                        fc = fc:sub(1, math.max(remaining - 50, 0)) .. '\n...[truncated]'
                    end
                    fc = maybe_diff(norm_file_path, fc) -- [MSV4:diff-revision]
                    local block = string.format('<file path="%s"%s>\n%s\n</file>', norm_file_path, file_status_attr, fc)
                    collected[#collected + 1] = block
                end
            end
        end
    end
    if #collected > 0 then
        local sep = '\n'
        context_block = sep .. '<project_context>' .. sep .. 'Relevant source files for reference (use as ground truth):' .. sep .. table.concat(collected, sep) .. sep .. '</project_context>'
    end
    -- Include thinking history so generate stage has awareness of prior reasoning
    if self.ctx and self.ctx.thoughts and #self.ctx.thoughts > 0 then
        -- [MSV2:thoughts-cap] last 3 thoughts, each <= 1500 chars
        local thoughts_lines = {}
        local start_idx = math.max(1, #self.ctx.thoughts - 2)
        for i = start_idx, #self.ctx.thoughts do
            local th = self.ctx.thoughts[i]
            local c = th.content or ""
            if #c > 1500 then c = c:sub(1, 1500) .. "...[truncated]" end
            table.insert(thoughts_lines, c)
        end
        context_block = context_block .. '\n\n<thinking_history>\n' .. table.concat(thoughts_lines, '\n') .. '\n</thinking_history>'
    end
    local template = self.prompts.generate_system or prompts.DEFAULT_GENERATE_SYSTEM
    return parsers.render(template, {
        context_block = context_block,
        tool_specific_hint = hint_block,
    })
end

return M