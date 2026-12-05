require("luacov")

-- Mock external dependencies
package.preload["logger"] = function()
    return { info = function() end, warn = function() end, error = function() end }
end
package.preload["utils"] = function()
    return {
        trim = function(s)
            if not s then return "" end
            return s:match("^%s*(.-)%s*$") or ""
        end,
    }
end
package.preload["context.config"] = function()
    return {}
end
package.preload["context.tokenizer"] = function()
    return { estimate_tokens = function(s) return math.floor(#(s or "") / 4) end }
end

local manager = require("context.manager")

-- Helper: create a mock ctx with history
local function make_ctx(history)
    return {
        config = { PROJECT_ROOT = "/tmp/test" },
        flow_config = {},
        history = { coder = history or {} },
        knowledge_base = {},
        file_states = {},
        pinned_files = {},
        turn_requested_files = {},
        execution_plan = {},
        current_turn = 0,
        global_access_counter = 0,
        file_access_rank = {},
        search_history = {},
        recent_tool_outputs = {},
        circuit_breaker_state = {},
        ms_executed = {},
    }
end

describe("optimize_context / summarize_history", function()

    -- ================================================================
    -- SECTION 1: summarize_history — system prompt preservation
    -- ================================================================
    describe("summarize_history preserves system prompt", function()

        it("keeps index 1 (system prompt) intact after summarization", function()
            local history = {
                [1] = { role = "system", content = "You are a helpful assistant. Follow all rules." },
                [2] = { role = "user", content = "Hello, what can you do?" },
                [3] = { role = "assistant", content = "I can help with many things!" },
                [4] = { role = "user", content = "Read the file main.lua" },
                [5] = { role = "assistant", content = "Here is the content of main.lua..." },
                [6] = { role = "user", content = "Now fix the bug on line 42" },
                [7] = { role = "assistant", content = "Fixed. Changed variable x to y." },
            }
            local ctx = make_ctx(history)

            manager.summarize_history(ctx, "coder", 3)

            -- BUG: currently index 1 gets eaten into the summary
            assert.are.equal("system", history[1].role,
                "System prompt must remain at index 1 after summarize_history")
            assert.is.truthy(history[1].content:find("helpful assistant"),
                "System prompt content must be preserved verbatim")
        end)

        it("inserts summary at position 2 (right after system prompt)", function()
            local history = {
                [1] = { role = "system", content = "SYSTEM PROMPT ANCHOR" },
                [2] = { role = "user", content = "msg1" },
                [3] = { role = "assistant", content = "reply1" },
                [4] = { role = "user", content = "msg2" },
                [5] = { role = "assistant", content = "reply2" },
                [6] = { role = "user", content = "msg3" },
                [7] = { role = "assistant", content = "reply3" },
            }
            local ctx = make_ctx(history)

            manager.summarize_history(ctx, "coder", 3)

            -- BUG: currently summary is appended at the END instead of position 2
            assert.is.truthy(history[2].content:find("SUMMARY"),
                "Summary must be at index 2 (right after system prompt), got: " .. tostring(history[2].content:sub(1, 50)))
        end)

        it("maintains chronological order: [system, summary, ...recent messages]", function()
            local history = {
                [1] = { role = "system", content = "SYS" },
                [2] = { role = "user", content = "old_msg_1" },
                [3] = { role = "assistant", content = "old_reply_1" },
                [4] = { role = "user", content = "old_msg_2" },
                [5] = { role = "assistant", content = "old_reply_2" },
                [6] = { role = "user", content = "recent_msg" },
                [7] = { role = "assistant", content = "recent_reply" },
            }
            local ctx = make_ctx(history)

            manager.summarize_history(ctx, "coder", 2)

            -- Expected structure: [system, summary, recent_msg, recent_reply]
            assert.are.equal("system", history[1].role)
            assert.is.truthy(history[2].content:find("SUMMARY"),
                "Index 2 should be the summary")
            -- The last keep_count messages should be at the end in order
            local last = #history
            assert.are.equal("user", history[last - 1].role,
                "Second-to-last should be a recent user message")
            assert.are.equal("assistant", history[last].role,
                "Last should be a recent assistant message")
        end)

    end)

    -- ================================================================
    -- SECTION 2: summarize_history — edge cases
    -- ================================================================
    describe("summarize_history edge cases", function()

        it("returns 'Nothing to summarize' when history <= keep_count", function()
            local history = {
                [1] = { role = "system", content = "SYS" },
                [2] = { role = "user", content = "hello" },
            }
            local ctx = make_ctx(history)
            local result = manager.summarize_history(ctx, "coder", 3)
            assert.is.truthy(result:find("Nothing"))
        end)

        it("defaults keep_count to 3 when nil", function()
            local history = {
                [1] = { role = "system", content = "SYS" },
                [2] = { role = "user", content = "m1" },
                [3] = { role = "assistant", content = "r1" },
                [4] = { role = "user", content = "m2" },
                [5] = { role = "assistant", content = "r2" },
                [6] = { role = "user", content = "m3" },
                [7] = { role = "assistant", content = "r3" },
            }
            local ctx = make_ctx(history)
            manager.summarize_history(ctx, "coder", nil)

            -- Should keep last 3: m3, r3 + one more
            -- After fix: [system, summary, ...last 3]
            assert.are.equal("system", history[1].role,
                "System prompt preserved even with default keep_count")
        end)

    end)

    -- ================================================================
    -- SECTION 3: optimize_context tool — JSON parsing & operations
    -- ================================================================
    describe("optimize_context tool (via manager)", function()

        it("removes files from knowledge_base", function()
            local ctx = make_ctx({})
            ctx.knowledge_base["src/a.lua"] = "content_a"
            ctx.knowledge_base["src/b.lua"] = "content_b"
            ctx.file_states["src/a.lua"] = "READ"
            ctx.file_states["src/b.lua"] = "READ"

            manager.optimize_context(ctx, { remove_files = {"src/a.lua"} })

            assert.is_nil(ctx.knowledge_base["src/a.lua"])
            assert.are.equal("content_b", ctx.knowledge_base["src/b.lua"])
        end)

        it("pins and unpins files", function()
            local ctx = make_ctx({})
            ctx.knowledge_base["core.h"] = "header content"

            manager.optimize_context(ctx, { pin_files = {"core.h"} })
            assert.is.truthy(ctx.pinned_files["core.h"])

            manager.optimize_context(ctx, { unpin_files = {"core.h"} })
            assert.is_nil(ctx.pinned_files["core.h"])
        end)

        it("updates task summary", function()
            local ctx = make_ctx({})
            ctx.task_summary = "old summary"

            manager.optimize_context(ctx, { update_summary = "Fixed the login bug in auth.lua" })

            assert.are.equal("Fixed the login bug in auth.lua", ctx.task_summary)
        end)

        it("handles empty instructions gracefully", function()
            local ctx = make_ctx({})
            -- Should not error
            manager.optimize_context(ctx, {})
        end)

        it("summarize_history via optimize_context preserves system prompt", function()
            local history = {
                [1] = { role = "system", content = "You are E-va agent. Rules apply." },
                [2] = { role = "user", content = "task 1" },
                [3] = { role = "assistant", content = "done 1" },
                [4] = { role = "user", content = "task 2" },
                [5] = { role = "assistant", content = "done 2" },
                [6] = { role = "user", content = "task 3" },
                [7] = { role = "assistant", content = "done 3" },
            }
            local ctx = make_ctx(history)

            manager.optimize_context(ctx, {
                summarize_history = { agent_name = "coder", keep_count = 2 }
            })

            assert.are.equal("system", history[1].role,
                "System prompt must survive optimize_context summarize_history call")
        end)

    end)

end)