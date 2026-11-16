-- Busted: consecutive_recoveries persists across turns, resets on success/conversation.
local cmd_flow = require("context.command_flow")
describe("MSV4 recoveries persistence", function()
    local ctx, executor, invalid
    before_each(function()
        ctx = {
            history = {},
            consecutive_recoveries = 0,
            flow_config = {
                command_flow = { max_retries = 3 },
                storage = { max_history_messages = 100, max_history_tokens = 50000 },
                compression = { max_tool_output_bytes = 4096 }
            },
            config = { AGENTS = { A = {} } }
        }
        invalid = true
        executor = {
            parse_command = function()
                if invalid then return "bad:cmd" else return nil end
            end,
            validate_command = function() return false, "nope" end,
        }
    end)
    it("third invalid command returns ERROR (not infinite RETRY)", function()
        local r1 = cmd_flow.process_turn_response(ctx, "A", "raw", executor)
        local r2 = cmd_flow.process_turn_response(ctx, "A", "raw", executor)
        local r3 = cmd_flow.process_turn_response(ctx, "A", "raw", executor)
        assert.equals("RETRY", r1.type)
        assert.equals("RETRY", r2.type)
        assert.equals("ERROR", r3.type)
    end)
    it("conversation resets the streak", function()
        cmd_flow.process_turn_response(ctx, "A", "raw", executor)
        invalid = false
        cmd_flow.process_turn_response(ctx, "A", "raw", executor)
        assert.equals(0, ctx.consecutive_recoveries)
        invalid = true
        local r = cmd_flow.process_turn_response(ctx, "A", "raw", executor)
        assert.equals("RETRY", r.type)
    end)
    it("counter persists across simulated turns (no per-turn reset)", function()
        -- Simulate: turn 1 has 2 invalid commands
        local r1 = cmd_flow.process_turn_response(ctx, "A", "raw", executor)
        local r2 = cmd_flow.process_turn_response(ctx, "A", "raw", executor)
        assert.equals(2, ctx.consecutive_recoveries)
        -- Simulate: turn 2 starts (no reset), one more invalid → ERROR
        local r3 = cmd_flow.process_turn_response(ctx, "A", "raw", executor)
        assert.equals("ERROR", r3.type)
    end)
end)