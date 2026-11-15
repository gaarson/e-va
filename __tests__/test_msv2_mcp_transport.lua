-- Mock ipc_mcp BEFORE requiring mcp_client
local call_count = 0
package.preload["ipc_mcp"] = function()
    return {
        spawn_mcp = function(cmd) return {} end,
        mcp_write = function(proc, data)
            call_count = call_count + 1
            return true
        end,
        mcp_read = function(proc)
            -- First call: normal response with text + image
            if call_count == 1 then
                return '{"jsonrpc":"2.0","id":1,"result":{"isError":false,"content":[{"type":"text","text":"hello"},{"type":"image","data":"aGVsbG8=","mimeType":"image/png"}]}}'
            end
            -- Second call: isError response
            return '{"jsonrpc":"2.0","id":2,"result":{"isError":true,"content":[{"type":"text","text":"boom"}]}}'
        end,
    }
end
local mcp = require("tools.mcp_client")
-- Test 1: normal call with images
local added = {}
local ctx = { add_image = function(_, b64, mime) table.insert(added, { b64, mime }) end }
local res = mcp.execute_tool({}, "screenshot", "{}", ctx)
assert(res.output:find("hello", 1, true), "text missing")
assert(#res.images == 1, "images not returned from execute_tool")
-- images are injected by caller (tools/init.lua), NOT by mcp_client itself
-- so we verify they're in res.images but NOT auto-injected here
assert(#added == 0, "mcp_client should NOT inject images directly; caller does it")
-- Test 2: isError path
local res2 = mcp.execute_tool({}, "click", "{}", nil)
assert(res2.signal == "FAILURE", "isError must map to FAILURE signal")
assert(res2.output:find("[MCP EXECUTION ERROR]", 1, true), "isError must produce MCP EXECUTION ERROR output")
print("PASSED: test_msv2_mcp_transport")