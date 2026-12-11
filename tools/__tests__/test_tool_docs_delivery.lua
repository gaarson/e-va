-- tools/__tests__/test_tool_docs_delivery.lua
-- [DOCS-LEDGER] Deferred tool-documentation delivery.
-- Covers the whole pipeline introduced by the docs-ledger work:
--   1. render_doc()          — unified renderer, dual output contract (legacy envelope + machine tag)
--   2. collect/confirm       — queue drained into the recency block, ledger marked delivered
--   3. eviction re-injection — docs lost to history compaction are re-queued
--   4. tool_output_cap       — kind='tool_docs' bypasses head-prefix truncation
--   5. MS worker prompt      — the multi-stage worker receives the tool's full docs
package.preload["logger"] = function()
    return { info = function() end, warn = function() end, error = function() end }
end

-- [DOCS-LEDGER] Shared-process guard (no module reloading — that breaks other specs).
-- Some spec files install a `utils` stub via package.preload containing ONLY { trim }, and preload is
-- global for the whole busted run, so by the time this file loads require("utils") returns that stub.
-- context.builder captured utils as an upvalue at load time, hence collect_tool_docs() would call a nil
-- utf8_safe_truncate (the production code itself is fine: this spec passes when run on its own).
-- Fix: fill the missing helper into the ALREADY-LOADED table from utils.strings (dependency-free), so
-- builder's upvalue sees it too. Only adds a function; nothing existing is replaced or reloaded.
do
    local u = require("utils")
    if type(u) == "table" and type(u.utf8_safe_truncate) ~= "function" then
        u.utf8_safe_truncate = require("utils.strings").utf8_safe_truncate
    end
end

local registry = require("tool_registry")
local builder  = require("context.builder")
local messages = require("context.messages")
local prompts  = require("multi_stage_executor.prompts")
local pb       = require("multi_stage_executor.prompt_builders")

-- Register a deterministic tool so docs are predictable and no disk I/O is involved.
local function register_tool(name, desc)
    registry.register(name, desc or ("Docs for " .. name),
        "||| COMMAND |||\n" .. name .. ":path\n||| END_COMMAND |||",
        function(args) return { output = "RESULT: " .. tostring(args) } end,
        nil, nil, false)
end

-- Minimal but complete ctx for the builder paths (recency assembly touches many fields).
local function make_ctx(agent_name)
    agent_name = agent_name or "test_agent"
    return {
        -- tool_registry.execute() indexes ctx.config.AGENTS[agent_name] unguarded, so the table
        -- must exist even for tests that never exercise authorization.
        config = { PROJECT_ROOT = ".", AGENTS = { [agent_name or "test_agent"] = { allowed_tools = { "*" } } } },
        flow_config = {
            token_estimation = { chars_per_token = 3.5 },
            storage = { include_pinned_in_recency = false, max_history_messages = 100, max_history_tokens = 50000 },
            compression = { max_tool_output_bytes = 100 },
            context_injection = { tool_docs = { enabled = true, max_docs_per_turn = 4, max_doc_chars = 6000, max_pending = 8 } },
        },
        history = {},
        knowledge_base = {},
        file_states = {},
        pinned_files = {},
        turn_requested_files = {},
        promoted_files = {},
        execution_plan = {},
        last_actions = {},
        thoughts = {},
        search_history = {},
        images = {},
        current_turn = 1,
        tool_docs_pending = {},
    }
end

describe("[DOCS-LEDGER] Deferred tool documentation delivery", function()
    before_each(function()
        registry.tools = {}
        registry._manifest_cache = {}
        registry._manifest_cache_key = nil
    end)

    -- ================================================================
    -- SECTION 1: render_doc — unified renderer, dual contract
    -- ================================================================
    describe("render_doc", function()
        it("emits BOTH the legacy envelope and the machine-readable tag", function()
            register_tool("read_file", "Reads a file into memory")
            local doc = registry.render_doc("read_file", {})
            assert.is_string(doc)
            -- Legacy contract: bare-call / MCP-reveal consumers key off these markers.
            assert.is_not_nil(doc:find("%[TOOL_DOCS: read_file%]"))
            assert.is_not_nil(doc:find("%[END_TOOL_DOCS%]"))
            -- Machine contract: confirm_tool_docs() and recheck_doc_eviction() match on this tag.
            assert.is_not_nil(doc:find('<tool_docs name="read_file"', 1, true))
            assert.is_not_nil(doc:find("</tool_docs>", 1, true))
        end)

        it("includes description and usage example from the manifest", function()
            register_tool("search", "Fast RipGrep search")
            local doc = registry.render_doc("search", {})
            assert.is_not_nil(doc:find("Fast RipGrep search"))
            assert.is_not_nil(doc:find("search:path"))
        end)

        it("returns nil for an unknown tool (never a partial block)", function()
            assert.is_nil(registry.render_doc("nonexistent_tool_xyz", {}))
        end)

        it("appends the MULTI-STAGE note when the tool is MS-tagged", function()
            register_tool("patch")
            local agent_cfg = { multi_stage_tools = { "patch" } }
            local doc = registry.render_doc("patch", agent_cfg)
            assert.is_not_nil(doc:find("MULTI%-STAGE BEHAVIOR"))
        end)

        it("bare call on a tool requiring args returns the doc as doc_only", function()
            register_tool("read_file")
            local ctx = make_ctx()
            local res = registry.execute("read_file", ctx, "test_agent")
            assert.is_true(res.doc_only == true)
            assert.is_not_nil(res.output:find("%[TOOL_DOCS: read_file%]"))
        end)
    end)

    -- ================================================================
    -- SECTION 2: collect_tool_docs / confirm_tool_docs
    -- ================================================================
    describe("collect_tool_docs", function()
        it("returns empty block and no items when the queue is empty", function()
            local ctx = make_ctx()
            local block, items = builder.collect_tool_docs(ctx, "test_agent", {})
            assert.are.equal("", block)
            assert.are.equal(0, #items)
        end)

        it("wraps queued docs in a <tool_docs_pending> envelope", function()
            register_tool("read_file")
            local ctx = make_ctx()
            registry.maybe_queue_docs(ctx, "test_agent", "read_file", {})
            local block, items = builder.collect_tool_docs(ctx, "test_agent", {})
            assert.is_not_nil(block:find("<tool_docs_pending>", 1, true))
            assert.is_not_nil(block:find("</tool_docs_pending>", 1, true))
            assert.is_not_nil(block:find('<tool_docs name="read_file"', 1, true))
            assert.are.equal(1, #items)
            assert.are.equal("read_file", items[1].tool)
        end)

        it("does NOT mutate the queue (delivery is confirmed separately)", function()
            register_tool("read_file")
            local ctx = make_ctx()
            registry.maybe_queue_docs(ctx, "test_agent", "read_file", {})
            builder.collect_tool_docs(ctx, "test_agent", {})
            assert.are.equal(1, #rawget(ctx, "tool_docs_pending"))
        end)

        it("respects max_docs_per_turn and leaves the rest queued", function()
            register_tool("read_file")
            register_tool("search")
            local ctx = make_ctx()
            ctx.flow_config.context_injection.tool_docs.max_docs_per_turn = 1
            registry.maybe_queue_docs(ctx, "test_agent", "read_file", {})
            registry.maybe_queue_docs(ctx, "test_agent", "search", {})
            local block, items = builder.collect_tool_docs(ctx, "test_agent", {})
            assert.are.equal(1, #items)
            -- The undelivered doc must still be queued for a later turn.
            assert.are.equal(2, #rawget(ctx, "tool_docs_pending"))
            assert.is_not_nil(block:find('<tool_docs name="read_file"', 1, true))
        end)

        it("drops the OLDEST entries past max_pending (queue cannot grow unbounded)", function()
            register_tool("read_file")
            register_tool("search")
            local ctx = make_ctx()
            ctx.flow_config.context_injection.tool_docs.max_pending = 1
            registry.maybe_queue_docs(ctx, "test_agent", "read_file", {})
            registry.maybe_queue_docs(ctx, "test_agent", "search", {})
            -- The queue ceiling is enforced when the queue is DRAINED, not on enqueue.
            assert.are.equal(2, #rawget(ctx, "tool_docs_pending"))
            builder.collect_tool_docs(ctx, "test_agent", {})
            local pending = rawget(ctx, "tool_docs_pending")
            assert.are.equal(1, #pending)
            assert.are.equal("search", pending[1].tool)
        end)

        it("returns nothing when tool_docs.enabled is false", function()
            register_tool("read_file")
            local ctx = make_ctx()
            ctx.flow_config.context_injection.tool_docs.enabled = false
            registry.maybe_queue_docs(ctx, "test_agent", "read_file", {})
            local block, items = builder.collect_tool_docs(ctx, "test_agent", {})
            assert.are.equal("", block)
            assert.are.equal(0, #items)
        end)

        it("truncates an oversized doc to max_doc_chars", function()
            register_tool("read_file")
            local ctx = make_ctx()
            ctx.flow_config.context_injection.tool_docs.max_doc_chars = 40
            registry.maybe_queue_docs(ctx, "test_agent", "read_file", {})
            -- Inflate the queued doc beyond the ceiling.
            rawget(ctx, "tool_docs_pending")[1].doc = string.rep("A", 500)
            local block = builder.collect_tool_docs(ctx, "test_agent", {})
            assert.is_not_nil(block:find("%[DOC TRUNCATED: budget reached%]"))
        end)
    end)

    describe("confirm_tool_docs", function()
        it("removes the doc from the queue and marks the ledger delivered", function()
            register_tool("read_file")
            local ctx = make_ctx()
            ctx._current_agent = "test_agent"
            registry.maybe_queue_docs(ctx, "test_agent", "read_file", {})
            local block, items = builder.collect_tool_docs(ctx, "test_agent", {})
            builder.confirm_tool_docs(ctx, block, items)
            assert.are.equal(0, #rawget(ctx, "tool_docs_pending"))
            local entry = rawget(ctx, "_tools_first_call_seen").test_agent.read_file
            assert.is_true(entry.delivered)
            assert.is_false(entry.queued)
        end)

        it("keeps the doc queued when its text was truncated out of the prompt", function()
            register_tool("read_file")
            local ctx = make_ctx()
            ctx._current_agent = "test_agent"
            registry.maybe_queue_docs(ctx, "test_agent", "read_file", {})
            local _, items = builder.collect_tool_docs(ctx, "test_agent", {})
            -- Simulate a recency string that lost the doc block entirely.
            builder.confirm_tool_docs(ctx, "<dynamic_context>nothing here</dynamic_context>", items)
            assert.are.equal(1, #rawget(ctx, "tool_docs_pending"))
            local entry = rawget(ctx, "_tools_first_call_seen").test_agent.read_file
            assert.is_false(entry.delivered)
        end)

        it("gives up after max_attempts so a doc cannot loop forever", function()
            register_tool("read_file")
            local ctx = make_ctx()
            ctx._current_agent = "test_agent"
            registry.maybe_queue_docs(ctx, "test_agent", "read_file", {})
            for _ = 1, 3 do
                local _, items = builder.collect_tool_docs(ctx, "test_agent", {})
                builder.confirm_tool_docs(ctx, "no docs here", items)
            end
            assert.are.equal(0, #rawget(ctx, "tool_docs_pending"))
        end)

        it("is a no-op on an empty item list", function()
            local ctx = make_ctx()
            assert.has_no.errors(function() builder.confirm_tool_docs(ctx, "", {}) end)
        end)
    end)

    describe("recency placement", function()
        it("places the doc block FIRST so it survives truncation-from-end", function()
            register_tool("read_file")
            local ctx = make_ctx()
            -- A trailing optional block that a tight budget would sacrifice first.
            ctx._current_agent = "test_agent" -- reasoning echo only renders thoughts for the active agent
            table.insert(ctx.thoughts, { turn = 1, agent = "test_agent", content = "prior reasoning" })
            -- The doc must actually be queued, otherwise collect returns "" and there is nothing to place.
            registry.maybe_queue_docs(ctx, "test_agent", "read_file", {})
            local block = builder.collect_tool_docs(ctx, "test_agent", {})
            local recency = builder.get_recency_block(ctx, {}, block)
            local doc_pos = recency:find('<tool_docs name="read_file"', 1, true)
            local think_pos = recency:find("<your_previous_reasoning>", 1, true)
            assert.is_not_nil(doc_pos)
            assert.is_not_nil(think_pos)
            assert.is_true(doc_pos < think_pos, "docs must precede optional blocks")
        end)

        it("emits no doc block when nothing is queued", function()
            local ctx = make_ctx()
            local recency = builder.get_recency_block(ctx, {}, "")
            assert.is_nil(recency:find("<tool_docs_pending>", 1, true))
        end)
    end)

    -- ================================================================
    -- SECTION 3: eviction re-injection after history compaction
    -- ================================================================
    describe("recheck_doc_eviction", function()
        it("re-queues a delivered doc whose block vanished from history", function()
            register_tool("read_file")
            local ctx = make_ctx()
            ctx._current_agent = "test_agent"
            registry.maybe_queue_docs(ctx, "test_agent", "read_file", {})
            local block, items = builder.collect_tool_docs(ctx, "test_agent", {})
            builder.confirm_tool_docs(ctx, block, items)
            -- History no longer contains the doc (evicted by sliding window / token budget).
            messages.add_message(ctx, "test_agent", "user", "[SHELL] some unrelated output")
            local n = builder.recheck_doc_eviction(ctx)
            assert.are.equal(1, n)
            local entry = rawget(ctx, "_tools_first_call_seen").test_agent.read_file
            assert.is_false(entry.delivered)
            assert.is_true(entry.queued)
        end)

        it("leaves the ledger untouched while the doc is still present in history", function()
            register_tool("read_file")
            local ctx = make_ctx()
            ctx._current_agent = "test_agent"
            registry.maybe_queue_docs(ctx, "test_agent", "read_file", {})
            local block, items = builder.collect_tool_docs(ctx, "test_agent", {})
            builder.confirm_tool_docs(ctx, block, items)
            messages.add_message(ctx, "test_agent", "user", block, "tool_docs")
            assert.are.equal(0, builder.recheck_doc_eviction(ctx))
            local entry = rawget(ctx, "_tools_first_call_seen").test_agent.read_file
            assert.is_true(entry.delivered)
        end)

        it("returns 0 on a context with no ledger", function()
            local ctx = make_ctx()
            assert.are.equal(0, builder.recheck_doc_eviction(ctx))
        end)
    end)

    -- ================================================================
    -- SECTION 4: tool_output_cap exemption for kind='tool_docs'
    -- ================================================================
    describe("tool_output_cap exemption", function()
        it("does NOT truncate a doc payload tagged kind='tool_docs'", function()
            local ctx = make_ctx()
            local doc = "[TOOL_DOCS: read_file]\n" .. string.rep("x", 500) .. "\n[END_TOOL_DOCS]"
            messages.add_message(ctx, "test_agent", "user", doc, "tool_docs")
            assert.are.equal(#doc, #ctx.history.test_agent[1].content)
            assert.is_not_nil(ctx.history.test_agent[1].content:find("%[END_TOOL_DOCS%]"))
        end)

        it("STILL truncates the same payload when tagged kind='tool' (control)", function()
            local ctx = make_ctx()
            local doc = "[TOOL_DOCS: read_file]\n" .. string.rep("x", 500) .. "\n[END_TOOL_DOCS]"
            messages.add_message(ctx, "test_agent", "user", doc, "tool")
            assert.is_true(#ctx.history.test_agent[1].content < #doc)
            assert.is_not_nil(ctx.history.test_agent[1].content:find("%[truncated%]"))
        end)

        it("preserves the kind field on the stored message", function()
            local ctx = make_ctx()
            messages.add_message(ctx, "test_agent", "user", "docs", "tool_docs")
            assert.are.equal("tool_docs", ctx.history.test_agent[1].kind)
        end)
    end)

    -- ================================================================
    -- SECTION 5: multi-stage worker receives the tool docs
    -- ================================================================
    describe("MS worker generate prompt", function()
        local function make_host(template)
            -- Explicit description so the assertion below can pin the exact rendered text.
            register_tool("read_file", "Reads a file into memory")
            return {
                intent = { TOOL = "read_file" },
                intent_raw = "read the config file",
                prompts = template and { generate_user = template } or prompts,
                ctx = { config = { AGENTS = { test_agent = { allowed_tools = { "*" } } } } },
                agent_name = "test_agent",
                tool_failures = {},
            }
        end

        it("injects the full tool docs into the default template", function()
            local msg = pb.build_generate_user_message(make_host(nil))
            assert.is_not_nil(msg:find('<tool_docs name="read_file"', 1, true))
            assert.is_not_nil(msg:find("Reads a file into memory"))
        end)

        it("does not leak the literal placeholder text", function()
            local msg = pb.build_generate_user_message(make_host(nil))
            assert.is_nil(msg:find("{tool_docs_block}", 1, true))
        end)

        it("appends docs when the active template lacks the placeholder", function()
            local msg = pb.build_generate_user_message(
                make_host("Generate for {intent_text}\n{feedback_block}"))
            assert.is_not_nil(msg:find('<tool_docs name="read_file"', 1, true))
            assert.is_not_nil(msg:find("Generate for read the config file", 1, true))
        end)

        it("substitutes an empty string when the tool is unknown", function()
            local host = make_host(nil)
            host.intent.TOOL = "nonexistent_tool_xyz"
            local msg = pb.build_generate_user_message(host)
            assert.is_nil(msg:find("<tool_docs", 1, true))
            assert.is_nil(msg:find("{tool_docs_block}", 1, true))
        end)

        it("keeps the FEEDBACK block for a repeatedly failing tool", function()
            local host = make_host(nil)
            host.tool_failures = { read_file = 2 }
            local msg = pb.build_generate_user_message(host)
            assert.is_not_nil(msg:find("<FEEDBACK>", 1, true))
            assert.is_not_nil(msg:find('<tool_docs name="read_file"', 1, true))
        end)
    end)
end)
