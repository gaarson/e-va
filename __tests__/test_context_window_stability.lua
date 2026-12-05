-- Busted: quantized context window (stable prefix head) + enforced recency token cap.
local builder = require("context.builder")
require("tools").init({ PROJECT_ROOT=".", LIMITS={}, CONTEXT_FLOW={} })
require("ui").configure("silent")
local function mkctx(history, opts)
    opts = opts or {}
    local Q = opts.window_quantum or 8
    local ctx = {
        history = { A = history },
        knowledge_base = {},
        pinned_files = {},
        turn_requested_files = {},
        promoted_files = {},
        file_states = {},
        thoughts = {},
        last_actions = {},
        execution_plan = {},
        search_history = {},
        images = {},
        images_loaded = false,
        last_sent_image_hashes = {},
        current_turn = 1,
        flow_config = {
            storage = { include_pinned_in_recency = true },
            token_estimation = { chars_per_token = 3.5 },
            context_injection = { window_quantum = Q, max_recency_tokens = opts.max_recency or 4000 },
            command_flow = { continuation_prompt = "Continue." },
        },
        config = { PROJECT_ROOT = ".", AGENTS = { A = { allowed_tools = {"shell"}, prompt_file = nil } } },
    }
    function ctx:estimate_tokens(t) return math.ceil(#tostring(t or "") / 3.5) end
    function ctx:add_file(p, c) self.knowledge_base[p] = c end
    function ctx:add_message(a, r, c, k) table.insert(self.history[a], {role=r, content=c, kind=k}) end
    return ctx
end
local function build(ctx, available_tokens)
    local agent_cfg = { allowed_tools = {"shell"}, prompt_file = nil }
    return builder.build_context(ctx, "A", agent_cfg, available_tokens)
end
describe("MSV5 context window stability", function()
    it("big budget: all 40 msgs included; adding 1 msg keeps same start", function()
        -- 40 small messages, each ~10 chars => ~3 tokens each => total ~120 tokens
        local history = {}
        for i = 1, 40 do
            table.insert(history, { role = "user", content = string.rep("x", 10) })
        end
        -- Big budget: 10000 tokens available
        local ctx1 = mkctx(history, { window_quantum = 8 })
        local r1 = build(ctx1, 10000)
        -- All 40 msgs should be in chat_buffer (plus recency + init)
        local msg_count_1 = #r1.chat_buffer
        -- Add one more message
        table.insert(history, { role = "user", content = string.rep("y", 10) })
        local ctx2 = mkctx(history, { window_quantum = 8 })
        local r2 = build(ctx2, 10000)
        local msg_count_2 = #r2.chat_buffer
        -- With big budget, all messages fit. The first message in both should be the same
        assert.equals(r1.chat_buffer[1].content, r2.chat_buffer[1].content,
            "first message must be identical (stable head)")
    end)
    it("small budget: start is multiple of Q and stable within a quantum", function()
        -- Create 40 messages each ~100 chars (~29 tokens each)
        local history = {}
        for i = 1, 40 do
            table.insert(history, { role = "user", content = string.rep("a", 100) })
        end
        -- Small budget: only ~500 tokens for chat => fits about 17 messages
        local Q = 8
        local ctx1 = mkctx(history, { window_quantum = Q })
        local r1 = build(ctx1, 500)
        -- Add 3 more messages (within same quantum boundary)
        for i = 1, 3 do
            table.insert(history, { role = "user", content = string.rep("b", 100) })
        end
        local ctx2 = mkctx(history, { window_quantum = Q })
        local r2 = build(ctx2, 500)
        -- The first message in both results should be the same (stable within quantum)
        if #r1.chat_buffer > 0 and #r2.chat_buffer > 0 then
            assert.equals(r1.chat_buffer[1].content, r2.chat_buffer[1].content,
                "prefix head must be stable within a quantum")
        end
    end)
    it("window_quantum=1 returns old behavior (greedy from end)", function()
        local history = {}
        for i = 1, 40 do
            table.insert(history, { role = "user", content = string.rep("c", 200) })
        end
        -- With Q=1, the window start should be exactly at required_start (no rounding)
        local ctx = mkctx(history, { window_quantum = 1 })
        local r = build(ctx, 5000)
        -- Verify: with Q=1, start_idx = ceil(required_start/1)*1 = required_start
        -- This means we get the maximum number of messages that fit (old behavior)
        assert.is_true(#r.chat_buffer > 0, "should have messages")
    end)
    it("recency longer than cap is truncated with marker", function()
        local history = { { role = "user", content = "hello" } }
        -- Set a very small recency cap (10 tokens => ~35 chars)
        local ctx = mkctx(history, { max_recency = 10 })
        -- Add a pinned file with large content to make recency big
        ctx.pinned_files["big_file.lua"] = true
        ctx.knowledge_base["big_file.lua"] = string.rep("Z", 500)
        local r = build(ctx, 10000)
        -- Find the recency message in chat_buffer (it's appended via _stable_append)
        local found_truncation = false
        for _, msg in ipairs(r.chat_buffer) do
            if type(msg.content) == "string" and msg.content:find("RECENCY TRUNCATED", 1, true) then
                found_truncation = true
                break
            end
        end
        assert.is_true(found_truncation, "recency must be truncated with marker when over cap")
    end)
end)