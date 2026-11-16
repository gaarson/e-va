-- Busted: poll passes short timeout; quiet process stays alive; EOF marks dead.
local read_args, mode = {}, "timeout"
package.preload["ipc_mcp"] = function()
    return {
        spawn_mcp = function() return {} end,
        mcp_write = function() return true end,
        mcp_read = function(proc, timeout)
            read_args[#read_args + 1] = timeout
            if mode == "eof" then return nil, "EOF (MCP server died)" end
            return nil, "Timeout"
        end,
    }
end

package.loaded["tools.shell_session"] = nil
local ss = require("tools.shell_session")

describe("MSV6 shell session", function()
    it("poll uses 1s read timeout, never default 30", function()
        read_args = {}
        mode = "timeout"
        local s = ss.start("sleep 100")
        assert.is_not_nil(s)
        assert.is_true(#read_args > 0)
        for _, t in ipairs(read_args) do
            assert.equals(1, t)
        end
        assert.is_true(s.alive, "quiet process must NOT be marked dead on timeout")
        ss.close(s.id)
    end)

    it("EOF marks session dead", function()
        mode = "eof"
        read_args = {}
        local s = ss.start("true")
        assert.is_false(s.alive)
        mode = "timeout"
    end)
end)