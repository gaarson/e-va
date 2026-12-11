-- Test: the three HANDOFF knobs added to config.lua defaults are actually WIRED.
--
-- Why this file exists: config entries that nothing verifies rot into decoration.
-- `auto_load_plan_files` already demonstrated the failure mode -- it sat in the
-- defaults, looked authoritative, and was read by a call site that threw away its
-- return value. These specs pin the observable behaviour of the three knobs that
-- were documented in docs/HANDOFF-cheatsheet.md but had ZERO test coverage:
--
--   lazy_mode                   -> non-plan files become <handoff_file .../> stubs
--   max_handoff_file_size       -> oversized non-plan files force lazy form
--   evict_from_kb_after_handoff -> injected non-plan files leave the knowledge_base
--
-- Contract asserted here (see context/handoff.lua should_be_lazy/inject_file):
--   * execution-plan targets are NEVER lazy and NEVER evicted, regardless of flags
--   * lazy form emits <handoff_file path=... lines=... status=.../>
--   * full form emits <file_context path=... status=...</file_context>

describe("Handoff lazy/eviction knobs", function()
    local handoff

    setup(function()
        package.loaded["utils"] = {
            trim = function(s) return (tostring(s or ""):gsub("^%s*(.-)%s*$", "%1")) end,
            normalize_path = function(root, p) return p end,
            read_file_range = function() return nil end,
            -- config.lua merges sampler/base param tables through this at M.get() time, so the
            -- config-defaults guard below cannot require("config") without it. Behaviour is
            -- irrelevant here; only "does not raise" matters.
            deep_merge = function(a, b)
                local out = a or {}
                for k, v in pairs(b or {}) do
                    if type(v) == "table" and type(out[k]) == "table" then
                        out[k] = package.loaded["utils"].deep_merge(out[k], v)
                    else
                        out[k] = v
                    end
                end
                return out
            end,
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
            get_plan_text = function(ctx) return "" end,
            get_actions_text = function(ctx) return "" end,
        }
        package.loaded["context.config"] = { get_flow_config = function() return {} end }
        package.loaded["context.images"] = {
            inject_images_into_messages = function(ctx, msgs) return msgs, 0, {} end,
            get_image_summary = function() return "" end,
        }

        handoff = require("context.handoff")
    end)

    -- Mirrors the fixture shape in test_handoff_memo_preservation.lua so both
    -- suites fail identically if the handoff contract moves underneath them.
    local function make_ctx(overrides)
        local ctx = {
            config = {
                PROJECT_ROOT = "/tmp/test_project",
                HANDOFF = {
                    enabled = true,
                    clear_history = "full",
                    memo_sections = { "execution_plan" },
                    max_memo_tokens = 4000,
                    pass_knowledge_base = true,
                    pass_pinned_files = false,
                    pass_requested_files = false,
                    lazy_mode = false,
                    max_handoff_file_size = 50000,
                    evict_from_kb_after_handoff = false,
                    pin_plan_targets = true,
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

    local function last_block(ctx, agent)
        local hist = ctx.history[agent] or {}
        local last = hist[#hist]
        return (last and last.content) or ""
    end

    -- ========================================================================
    -- lazy_mode
    -- ========================================================================

    it("lazy_mode stubs non-plan files but keeps plan targets full", function()
        local ctx = make_ctx({
            knowledge_base = {
                ["plan_target.lua"] = "local a = 1\n",
                ["extra.lua"] = "local b = 2\n",
            },
            execution_plan = { { file = "plan_target.lua", instruction = "touch" } },
        })
        ctx.config.HANDOFF.lazy_mode = true

        handoff.inject_handoff_files(ctx, "CODER")

        local block = last_block(ctx, "CODER")
        assert.is_truthy(block:find('<file_context path="plan_target.lua"', 1, true),
            "plan target must be injected in full even under lazy_mode")
        assert.is_truthy(block:find('<handoff_file path="extra.lua"', 1, true),
            "non-plan file must degrade to a stub under lazy_mode")
        assert.is_nil(block:find('<file_context path="extra.lua"', 1, true),
            "non-plan file must NOT carry full content under lazy_mode")
    end)

    it("lazy_mode off injects small non-plan files in full", function()
        local ctx = make_ctx({
            knowledge_base = { ["extra.lua"] = "local b = 2\n" },
        })
        ctx.config.HANDOFF.lazy_mode = false

        handoff.inject_handoff_files(ctx, "CODER")

        local block = last_block(ctx, "CODER")
        assert.is_truthy(block:find('<file_context path="extra.lua"', 1, true))
        assert.is_nil(block:find('<handoff_file path="extra.lua"', 1, true))
    end)

    -- ========================================================================
    -- max_handoff_file_size
    -- ========================================================================

    it("oversized non-plan file goes lazy even when lazy_mode is off", function()
        local ctx = make_ctx({
            knowledge_base = { ["big.lua"] = string.rep("x", 60000) },
        })
        ctx.config.HANDOFF.lazy_mode = false
        ctx.config.HANDOFF.max_handoff_file_size = 50000

        handoff.inject_handoff_files(ctx, "CODER")

        local block = last_block(ctx, "CODER")
        assert.is_truthy(block:find('<handoff_file path="big.lua"', 1, true),
            "a file above the size ceiling must be stubbed regardless of lazy_mode")
        assert.is_nil(block:find('<file_context path="big.lua"', 1, true))
    end)

    it("an oversized PLAN target is still injected in full", function()
        local ctx = make_ctx({
            knowledge_base = { ["big_plan.lua"] = string.rep("y", 60000) },
            execution_plan = { { file = "big_plan.lua", instruction = "fix" } },
        })
        ctx.config.HANDOFF.lazy_mode = true
        ctx.config.HANDOFF.max_handoff_file_size = 50000

        handoff.inject_handoff_files(ctx, "CODER")

        local block = last_block(ctx, "CODER")
        assert.is_truthy(block:find('<file_context path="big_plan.lua"', 1, true),
            "plan targets bypass the size ceiling -- they are the whole point of the handoff")
    end)

    it("stub form reports line count and status", function()
        local ctx = make_ctx({
            knowledge_base = { ["extra.lua"] = "local b = 2\nlocal c = 3\n" },
            file_states = { ["extra.lua"] = "MODIFIED" },
        })
        ctx.config.HANDOFF.lazy_mode = true

        handoff.inject_handoff_files(ctx, "CODER")

        local block = last_block(ctx, "CODER")
        assert.is_truthy(block:find('lines="2"', 1, true), "stub must carry a line count")
        assert.is_truthy(block:find('status="MODIFIED"', 1, true), "stub must carry file state")
    end)

    -- ========================================================================
    -- evict_from_kb_after_handoff
    -- ========================================================================

    it("evict_from_kb_after_handoff drops non-plan files but never plan targets", function()
        local ctx = make_ctx({
            knowledge_base = {
                ["plan_target.lua"] = "local a = 1\n",
                ["extra.lua"] = "local b = 2\n",
            },
            execution_plan = { { file = "plan_target.lua", instruction = "touch" } },
        })
        ctx.config.HANDOFF.evict_from_kb_after_handoff = true

        handoff.inject_handoff_files(ctx, "CODER")

        assert.is_nil(ctx.knowledge_base["extra.lua"],
            "an injected non-plan file may leave the knowledge_base")
        assert.is_truthy(ctx.knowledge_base["plan_target.lua"],
            "plan targets must survive eviction -- they are re-read across stages")
    end)

    it("knowledge_base is untouched when eviction is off (default)", function()
        local ctx = make_ctx({
            knowledge_base = { ["extra.lua"] = "local b = 2\n" },
        })
        ctx.config.HANDOFF.evict_from_kb_after_handoff = false

        handoff.inject_handoff_files(ctx, "CODER")

        assert.is_truthy(ctx.knowledge_base["extra.lua"],
            "default behaviour must not mutate the knowledge_base")
    end)

    -- ========================================================================
    -- Regression guard: the knobs must stay reachable from config.lua
    -- ========================================================================

    it("config.lua exposes all three knobs with the documented defaults", function()
        local cfg = require("config").get()
        local h = cfg.HANDOFF
        assert.are.equal(false, h.lazy_mode, "lazy_mode default")
        assert.are.equal(50000, h.max_handoff_file_size, "max_handoff_file_size default")
        assert.are.equal(false, h.evict_from_kb_after_handoff, "evict_from_kb_after_handoff default")
    end)
end)