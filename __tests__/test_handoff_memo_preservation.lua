-- Test: Handoff memo preservation — rich architect memo should survive pipeline handoff.
-- Bug: delegate_plan sets ctx.handoff_memo, then pipeline calls generate_handoff_memo()
-- + set_handoff_memo() which OVERWRITES the rich memo with a structural one.
-- These tests assert CORRECT behavior (memo preserved). They FAIL while the bug exists.

describe("Handoff Memo Preservation", function()
    local handoff

    setup(function()
        package.loaded["utils"] = {
            trim = function(s) return (tostring(s or ""):gsub("^%s*(.-)%s*$", "%1")) end,
            normalize_path = function(root, p) return p end,
            read_file_range = function() return nil end,
        }
        package.loaded["JSON"] = {
            encode = function(t) return "{}" end,
            decode = function(s) return {} end,
        }
        package.loaded["context.manager"] = {
            get_history = function(ctx, agent) return ctx.history[agent] or {} end,
            add_message = function(ctx, agent, role, content)
                if not ctx.history[agent] then ctx.history[agent] = {} end
                table.insert(ctx.history[agent], { role = role, content = content })
            end,
            pin_file = function(ctx, path)
                if not ctx.pinned_files then ctx.pinned_files = {} end
                ctx.pinned_files[path] = true
            end,
        }
        package.loaded["context.builder"] = {
            get_plan_text = function(ctx)
                if not ctx.execution_plan or #ctx.execution_plan == 0 then return "" end
                local parts = {}
                for i, task in ipairs(ctx.execution_plan) do
                    table.insert(parts, string.format("Step %d: %s -> %s", i, task.file, task.instruction))
                end
                return table.concat(parts, "\n")
            end,
            get_actions_text = function(ctx)
                if not ctx.last_actions or #ctx.last_actions == 0 then return "" end
                local parts = {}
                for _, a in ipairs(ctx.last_actions) do
                    table.insert(parts, string.format("- %s: %s", a.type, a.summary))
                end
                return table.concat(parts, "\n")
            end,
        }
        package.loaded["context.config"] = { get_flow_config = function() return {} end }
        package.loaded["context.images"] = {
            inject_images_into_messages = function(ctx, msgs) return msgs, 0, {} end,
            get_image_summary = function() return "" end,
        }

        handoff = require("context.handoff")
    end)

    local function make_ctx(overrides)
        local ctx = {
            config = {
                PROJECT_ROOT = "/tmp/test_project",
                HANDOFF = {
                    enabled = true,
                    clear_history = "full",
                    memo_sections = { "execution_plan", "decisions", "files_modified", "remaining_tasks" },
                    max_memo_tokens = 4000,
                    auto_load_plan_files = false,
                    pass_knowledge_base = false,
                    pass_pinned_files = false,
                    pass_requested_files = false,
                },
            },
            flow_config = {
                token_estimation = { chars_per_token = 3.5 },
                storage = { include_pinned_in_recency = true },
                context_injection = {},
                command_flow = { continuation_prompt = "Continue." },
            },
            history = {},
            knowledge_base = {},
            pinned_files = {},
            file_states = {},
            last_actions = {},
            recent_tool_outputs = {},
            turn_requested_files = {},
            thoughts = {},
            execution_plan = nil,
            current_task_index = 1,
            handoff_memo = nil,
        }
        if overrides then
            for k, v in pairs(overrides) do ctx[k] = v end
        end
        return ctx
    end

    -- ========================================================================
    -- BUG TESTS: These assert CORRECT behavior. They FAIL while bug exists.
    -- ========================================================================

    it("rich architect memo survives pipeline handoff (generate + set)", function()
        local ctx = make_ctx({
            execution_plan = {
                { file = "src/main.c", instruction = "Fix bounds checking" },
                { file = "src/utils.c", instruction = "Add helper function" },
            },
            current_task_index = 1,
        })

        -- Simulate delegate_plan: sets rich memo
        local architect_memo = [[
ARCHITECT INSTRUCTIONS FOR CODER:
1. The bounds checking bug is in array access at line 42 of main.c
2. Use the existing safe_access() pattern from utils.c (see lines 15-30)
3. Do NOT modify the API signature — only internal logic
4. After fixing, run ./run_tests.sh to verify
]]
        ctx.handoff_memo = architect_memo

        -- Simulate pipeline forward transition:
        local memo = handoff.generate_handoff_memo(ctx, "ARCHITECT", {})
        handoff.set_handoff_memo(ctx, memo)

        -- CORRECT behavior: rich memo content must be preserved
        assert.is_truthy(
            ctx.handoff_memo:find("bounds checking bug is in array access", 1, true),
            "Architect's root cause explanation should survive handoff"
        )
        assert.is_truthy(
            ctx.handoff_memo:find("safe_access() pattern", 1, true),
            "Architect's specific implementation guidance should survive handoff"
        )
        assert.is_truthy(
            ctx.handoff_memo:find("Do NOT modify the API signature", 1, true),
            "Architect's constraints should survive handoff"
        )

        -- Structural info should ALSO be present
        assert.is_truthy(ctx.handoff_memo:find("<execution_plan>", 1, true))
        assert.is_truthy(ctx.handoff_memo:find("src/main.c", 1, true))
    end)

    it("full pipeline simulation: all architect context preserved after handoff", function()
        local ctx = make_ctx({
            execution_plan = {
                { file = "src/parser.c", instruction = "Add UTF-8 validation" },
                { file = "src/lexer.c", instruction = "Handle multi-byte tokens" },
            },
            current_task_index = 1,
        })

        -- delegate_plan sets rich memo
        local rich_memo = [[
CONTEXT: The parser crashes on input with embedded null bytes.
ROOT CAUSE: strlen() is used instead of explicit length tracking.
FIX STRATEGY: Replace all strlen() calls in parse_string() with the len parameter.
CONSTRAINTS: Do not change the public API. Keep backward compatibility.
VERIFICATION: Run ./run_tests.sh — test_parser_utf8 must pass.
]]
        ctx.handoff_memo = rich_memo

        -- Pipeline handoff
        local generated = handoff.generate_handoff_memo(ctx, "ARCHITECT", {})
        handoff.set_handoff_memo(ctx, generated)

        -- ALL architect context must be preserved
        assert.is_truthy(
            ctx.handoff_memo:find("strlen() is used instead of explicit length tracking", 1, true),
            "Root cause explanation must survive"
        )
        assert.is_truthy(
            ctx.handoff_memo:find("Do not change the public API", 1, true),
            "Constraints must survive"
        )
        assert.is_truthy(
            ctx.handoff_memo:find("test_parser_utf8 must pass", 1, true),
            "Verification instructions must survive"
        )

        -- Structural info also present
        assert.is_truthy(ctx.handoff_memo:find("src/parser.c", 1, true))
        assert.is_truthy(ctx.handoff_memo:find("Add UTF-8 validation", 1, true))
    end)

    it("CODER receives rich memo via inject_handoff_files after pipeline handoff", function()
        local ctx = make_ctx({
            execution_plan = {
                { file = "target.lua", instruction = "Fix null pointer" },
            },
            current_task_index = 1,
        })

        -- delegate_plan sets rich memo
        ctx.handoff_memo = "RICH: Fix the null pointer at line 10 by adding a guard clause before dereference."

        -- Pipeline handoff (overwrites memo)
        local generated = handoff.generate_handoff_memo(ctx, "ARCHITECT", {})
        handoff.set_handoff_memo(ctx, generated)

        -- Inject into CODER
        ctx.knowledge_base["target.lua"] = "local x = nil\nprint(x.field)"
        ctx.history["CODER"] = {}
        handoff.inject_handoff_files(ctx, "CODER")

        local coder_hist = ctx.history["CODER"]
        assert.is_truthy(#coder_hist > 0)
        local block = coder_hist[1].content

        -- The rich memo content must reach CODER
        assert.is_truthy(
            block:find("guard clause before dereference", 1, true),
            "CODER should receive architect's specific fix strategy"
        )
    end)

    -- ========================================================================
    -- REGRESSION TESTS: These verify existing correct behavior (should PASS now)
    -- ========================================================================

    it("generate_handoff_memo produces correct structural sections", function()
        local ctx = make_ctx({
            execution_plan = {
                { file = "a.lua", instruction = "Do A" },
                { file = "b.lua", instruction = "Do B" },
                { file = "c.lua", instruction = "Do C" },
            },
            current_task_index = 2,
            last_actions = {
                { type = "DECISION", summary = "Chose approach X over Y" },
                { type = "ACTION", summary = "Modified a.lua" },
            },
        })
        ctx.file_states["a.lua"] = "MODIFIED"

        local memo = handoff.generate_handoff_memo(ctx, "ARCHITECT", {})

        assert.is_truthy(memo:find("<execution_plan>", 1, true))
        assert.is_truthy(memo:find("a.lua", 1, true))
        assert.is_truthy(memo:find("Do A", 1, true))
        assert.is_truthy(memo:find("<decisions>", 1, true))
        assert.is_truthy(memo:find("Chose approach X over Y", 1, true))
        assert.is_truthy(memo:find("<files_modified>", 1, true))
        assert.is_truthy(memo:find("<remaining_tasks>", 1, true))
        assert.is_truthy(memo:find("b.lua", 1, true))
        assert.is_truthy(memo:find("c.lua", 1, true))
        assert.is_truthy(memo:find("<handoff_memo agent=\"ARCHITECT\">", 1, true))
        assert.is_truthy(memo:find("</handoff_memo>", 1, true))
    end)

    it("generate_handoff_memo with empty last_actions omits decisions section", function()
        local ctx = make_ctx({
            execution_plan = {
                { file = "x.lua", instruction = "Task X" },
            },
            current_task_index = 1,
            last_actions = {},
        })

        local memo = handoff.generate_handoff_memo(ctx, "ARCHITECT", {})

        assert.is_truthy(memo:find("<execution_plan>", 1, true))
        assert.is_falsy(memo:find("<decisions>", 1, true),
            "Decisions section should not appear when last_actions is empty")
        assert.is_truthy(memo:find("<remaining_tasks>", 1, true))
    end)

    it("inject_handoff_files without handoff_memo still injects files", function()
        local ctx = make_ctx({
            execution_plan = {
                { file = "target.lua", instruction = "Fix bug" },
            },
            current_task_index = 1,
            handoff_memo = nil,
        })
        ctx.knowledge_base["target.lua"] = "local x = 42"
        ctx.history["CODER"] = {}

        handoff.inject_handoff_files(ctx, "CODER")

        local coder_hist = ctx.history["CODER"]
        assert.is_truthy(#coder_hist > 0)
        assert.is_truthy(coder_hist[1].content:find("local x = 42", 1, true))
    end)

    it("set_handoff_memo overwrites (documenting current behavior)", function()
        local ctx = make_ctx({ handoff_memo = "ORIGINAL MEMO" })
        handoff.set_handoff_memo(ctx, "NEW MEMO")
        assert.equals("NEW MEMO", ctx.handoff_memo)
    end)
end)