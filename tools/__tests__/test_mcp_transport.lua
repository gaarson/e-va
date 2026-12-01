-- Mock ipc_mcp BEFORE requiring mcp_client
local last_id = 0
local last_tool = ""
package.preload["ipc_mcp"] = function()
    return {
        spawn_mcp = function(cmd) return {} end,
        mcp_write = function(proc, data)
            -- Extract id and tool name from the JSON request
            local id = data:match('"id"%s*:%s*(%d+)')
            if id then last_id = tonumber(id) end
            local name = data:match('"name"%s*:%s*"([^"]+)"')
            if name then last_tool = name end
            return true
        end,
        mcp_read = function(proc)
            -- "screenshot" tool: success with text + image
            if last_tool == "screenshot" then
                return string.format('{"jsonrpc":"2.0","id":%d,"result":{"isError":false,"content":[{"type":"text","text":"hello"},{"type":"image","data":"aGVsbG8=","mimeType":"image/png"}]}}', last_id)
            end
            -- Other tools: isError response
            return string.format('{"jsonrpc":"2.0","id":%d,"result":{"isError":true,"content":[{"type":"text","text":"boom"}]}}', last_id)
        end,
    }
end
local mcp = require("tools.mcp_client")
describe("mcp transport", function()
  it("normal call writes image to PICTURES_DIR with server prefix and returns nil images", function()
    local test_root = "/tmp/test_mcp_img"
    local pics_dir = test_root .. "/pics"
    os.execute("mkdir -p " .. pics_dir)
    local ctx = { config = { PROJECT_ROOT = test_root, PICTURES_DIR = "pics" } }
    local res = mcp.execute_tool({}, "screenshot", "{}", ctx, "browser")
    assert.is_truthy(res.output:find("hello", 1, true), "text missing")
    assert.is_nil(res.images, "images should be nil after file-write")
    -- Verify the file was written with server prefix
    local f = io.open(pics_dir .. "/browser_mcp.png", "rb")
    assert.is_not_nil(f, "browser_mcp.png should exist in pictures dir")
    local data = f:read("*a")
    f:close()
    assert.is_not_nil(data, "browser_mcp.png should not be empty")
    -- Verify decoded content matches expected (base64 "aGVsbG8=" = "hello")
    assert.equals("hello", data, "decoded image content mismatch")
    -- Cleanup
    os.execute("rm -rf " .. test_root)
  end)
  it("isError response maps to FAILURE signal with MCP EXECUTION ERROR", function()
    local res2 = mcp.execute_tool({}, "click", "{}", nil)
    assert.equals("FAILURE", res2.signal, "isError must map to FAILURE signal")
    assert.is_truthy(res2.output:find("[MCP EXECUTION ERROR]", 1, true), "isError must produce MCP EXECUTION ERROR output")
  end)
  it("falls back to in-memory images when ctx has no PICTURES_DIR", function()
    local ctx = { config = {} }
    local res = mcp.execute_tool({}, "screenshot", "{}", ctx)
    assert.is_truthy(res.output:find("hello", 1, true), "text missing")
    assert.is_not_nil(res.images, "images should be returned in-memory when no PICTURES_DIR")
    assert.equals(1, #res.images, "should have 1 image in fallback mode")
  end)
end)