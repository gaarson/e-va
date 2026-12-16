local utils = require("utils")
local registry = require("tool_registry")
local parsers = require("multi_stage_executor.parsers")
local prompts = require("multi_stage_executor.prompts")
-- [MS-REVIEW-VISIBILITY] Safe: logger.lua requires only io and os, so there is no import cycle.
local logger = require("logger")

-- ============================================================================
-- [MSV2:prompt-extract] Prompt composition, extracted verbatim from
-- multi_stage_executor/executor.lua. PURE STRUCTURAL REFACTOR: every literal
-- prompt string is byte-identical to the original. `host` is the executor
-- instance; all state lives on host fields.
-- ============================================================================

local M = {}

function M.build_intent_prompt(host, task, project_context)
    local self = host -- local alias keeps the extracted body byte-identical
    local tools_list = {}
    local guidelines = {}
    for name, tool in pairs(registry.tools) do
        if registry.is_tool_allowed(self.ctx.config.AGENTS[self.agent_name], name) then
            tools_list[#tools_list + 1] = string.format("- %s: %s", name, tool.desc or "(no description)")
            -- Collect intent guidelines from manifests
            if tool.manifest and tool.manifest.intent_guideline then
                guidelines[#guidelines + 1] = tool.manifest.intent_guideline
            end
        end
    end
    table.sort(tools_list)
    local guidelines_str = ""
    if #guidelines > 0 then
        guidelines_str = "\n\nTOOL SELECTION GUIDELINES:\n" .. table.concat(guidelines, "\n")
    end
    return parsers.render(self.prompts.intent, {
        task_description     = task or "",
        project_context      = project_context or "",
        available_tools_list = table.concat(tools_list, "\n"),
        tool_selection_guidelines = guidelines_str,
    })
end

function M.build_generate_user_message(host)
    local self = host -- local alias keeps the extracted body byte-identical
    local tool_name = self.intent and self.intent.TOOL or ""
    local feedback_block = ""
    if self.tool_failures and self.tool_failures[tool_name] and self.tool_failures[tool_name] >= 2 then
        feedback_block = "\n\n<FEEDBACK>\nThis tool ('" .. tool_name .. "') has failed " .. self.tool_failures[tool_name] .. " times previously.\nReview past corrections carefully and ensure the payload addresses ALL previous issues.\n</FEEDBACK>"
    end
    -- [DOCS-LEDGER] The MS worker never sees the main lane's recency block, so it would generate a
    -- payload blind to the tool's real argument contract. Render the full documentation for the
    -- intended tool here and hand it to the template via {tool_docs_block}.
    -- [DOCS-LEDGER] host has no agent_cfg field (executor.lua derives it locally), so resolve it from
    -- the context config. render_doc() tolerates nil, but passing nothing would drop agent-scoped docs.
    local agent_cfg = self.agent_cfg
        or (self.ctx and self.ctx.config and self.ctx.config.AGENTS and self.ctx.config.AGENTS[self.agent_name])
    local tool_docs_block = ""
    if tool_name ~= "" then
        local ok, doc = pcall(registry.render_doc, tool_name, agent_cfg)
        if ok and type(doc) == "string" and doc ~= "" then
            tool_docs_block = "\n\n" .. doc
        end
    end
    local template = self.prompts.generate_user or prompts.DEFAULT_GENERATE_USER
    -- [DOCS-LEDGER] render() leaves an unknown {placeholder} verbatim, so a template WITHOUT the
    -- placeholder would leak the literal text. Detect that and append the docs instead.
    if tool_docs_block ~= "" and not template:find("{tool_docs_block}", 1, true) then
        local rendered = parsers.render(template, {
            intent_text = self.intent_raw or "",
            feedback_block = feedback_block,
        })
        return rendered .. tool_docs_block
    end
    return parsers.render(template, {
        intent_text = self.intent_raw or "",
        feedback_block = feedback_block,
        tool_docs_block = tool_docs_block,
    })
end

-- [MS-REVIEW-VISIBILITY] Under --debug, print the exact artifact the reviewer is about
-- to judge. build_review_prompt is the SINGLE funnel for every review prompt (reached
-- from result_ingest.feed_execution_result and executor:build_review_prompt) and it
-- applies NO truncation, so what is dumped here is byte-identical to what the reviewer
-- model receives in {execution_output}: '--- UNIFIED DIFF ---' for patch, '--- FILE
-- CONTENT ---' for create_file. Dumping here rather than in the tools avoids duplicating
-- artifact-extraction logic in two places.
-- Guarded by type checks because several specs swap in a partial logger stub.
local function dump_review_artifact(host, tool_name)
    if type(logger) ~= "table" then return end
    if type(logger.is_debug) ~= "function" or type(logger.debug_dump) ~= "function" then return end
    local ok_flag, is_dbg = pcall(logger.is_debug)
    if not ok_flag or not is_dbg then return end
    if not is_dbg then return end
    local body = tostring(host.last_result or "<no execution result>")
    local title = string.format("REVIEW INPUT [%s] file=%s iteration=%s",
        tostring(tool_name or "?"), tostring(host.file_path or "<none>"), tostring(host.iteration or "?"))
    pcall(logger.debug_dump, title, body)
end
-- [MS-REVIEW-TRACE] ALWAYS-ON structured trace of the review artifact.
--
-- WHY: dump_review_artifact below only fires under --debug, so in normal
-- operation there was NO persistent evidence of what the reviewer was actually
-- shown. When a review loop approves something wrong, the first question is
-- always "did the reviewer even SEE the diff?" -- and that question was
-- unanswerable without reproducing the run under a debug flag.
--
-- This records METADATA ONLY (sizes, diff presence, hunk count), never the
-- artifact body, so it is cheap enough to leave on permanently and cannot
-- flood the log with file contents.
--
-- HUNK COUNT is the load-bearing field: a diff with zero hunks means the tool
-- reported a mutation while producing no visible change, which is exactly the
-- class of silent failure this whole trace exists to expose.
local function trace_review_artifact(host, tool_name)
    if type(logger) ~= "table" or type(logger.info) ~= "function" then return end
    local body = tostring(host.last_result or "")
    -- Diff detection mirrors the tools' own contract: patch and create_file both
    -- emit the '\n--- UNIFIED DIFF ---\n' sentinel. A bare compute_diff result
    -- (the generate-stage revision view) opens with '--- <label>' instead and is
    -- NOT an execution artifact, so it is correctly excluded here.
    local has_diff = body:find("\n--- UNIFIED DIFF ---\n", 1, true) ~= nil
    local hunks = 0
    if has_diff then
        for line in (body .. "\n"):gmatch("([^\n]*)\n") do
            if line:sub(1, 3) == "@@ " then hunks = hunks + 1 end
        end
    end
    local ok, msg = pcall(string.format,
        "[MS-REVIEW-TRACE] tool=%s file=%s iteration=%s artifact_bytes=%d diff=%s hunks=%d",
        tostring(tool_name or "?"),
        tostring(host.file_path or "<none>"),
        tostring(host.iteration or "?"),
        #body,
        has_diff and "yes" or "no",
        hunks)
    if ok then
        -- pcall'd: a logging failure must never break the review prompt.
        pcall(logger.info, msg)
    end
end

function M.build_review_prompt(host)
    local self = host -- local alias keeps the extracted body byte-identical
    local tool_name = self.intent and self.intent.TOOL or ""
    local tool = registry.tools[tool_name]
    local tool_checks = ""
    if tool and tool.manifest then
        if type(tool.manifest.review_checks) == "function" then
            local cok2, cout = pcall(tool.manifest.review_checks) -- [MSV5:hook-hardening]
            tool_checks = (cok2 and type(cout) == "string") and cout or ""
        elseif tool.manifest.review_checks then
            tool_checks = tool.manifest.review_checks
        end
    end
    local checks_block = ""
    if tool_checks ~= "" then
        checks_block = "\n\n" .. tool_checks
    end

    local rendered = parsers.render(self.prompts.review, {
        intent_text      = self.intent_raw or "",
        payload_text     = self.payload or "",
        execution_output = self.last_result or "",
        tool_specific_checks = checks_block,
    })
    trace_review_artifact(self, tool_name) -- [MS-REVIEW-TRACE] always on
    dump_review_artifact(self, tool_name)  -- full body, --debug only
    return rendered
end

function M.build_next_action_prompt(host)
    local self = host -- local alias keeps the extracted body byte-identical
    local obs = self.observations[#self.observations] or self.last_result or ""
    -- [DIFF-AWARE-TRUNCATE] Observations and last_result may carry a unified diff. Head-slicing at
    -- 6000 chars cut the hunk mid-line, so the reader could not distinguish "the diff is large"
    -- from "the patch only partly applied". The diff is preserved byte-intact; the budget is spent
    -- on the surrounding prose instead.
    if #obs > 6000 then obs = utils.preserve_diff_truncate(obs, 6000) end
    local max_steps = (self.readonly_profile.policy and self.readonly_profile.policy.max_steps) or 1
    -- [MSV3:multi-tool] allow switching among read-only siblings of the same MCP server
    local tools_block, format_rule
    if self.episode_tools and #self.episode_tools > 1 then
      tools_block = "Allowed tools:\n" .. table.concat(self.episode_tools, "\n")
      format_rule = "Otherwise output ONLY one line: tool_name:{json payload} using an allowed tool."
    else
      tools_block = "Tool: " .. tostring(self.intent.TOOL)
      format_rule = "Otherwise output ONLY a new JSON payload for the SAME tool to gather the missing data."
    end
    return string.format([[
[NEXT ACTION - EPISODE]
Goal: %s
%s
Steps used: %d / %d
Latest observation:
<observation>
%s
</observation>
If the goal is satisfied, output exactly: DONE
%s
No explanations, no markers.]],
        self.intent.GOAL, tools_block, self.readonly_steps, max_steps, obs, format_rule)
end

return M
