package.preload["ipc_mcp"] = function() return { spawn_mcp=function() return {} end } end
local mcp = require("tools.mcp_client")
local mf = mcp.build_manifest({
    name = "navigate",
    description = "Open URL",
    inputSchema = { type="object", required={"url"}, properties={ url={type="string"} } },
    annotations = { readOnlyHint=false, destructiveHint=true },
})
assert(mf.validate_payload('{"url":"https://x"}') == true)
assert(mf.validate_payload('{}') == false)
assert(mf.validate_payload('{"url":42}') == false)
assert(mf.validate_payload('not json') == false)
assert(mf.classify({ output="[MCP EXECUTION ERROR]: x" }) == false)
assert(mf.classify({ output="ok" }) == true)
assert(mf.ms.dedup == "exact" and mf.ms.read_only == false and mf.ms.policy.hitl_on_mutate == true)
local ro = mcp.build_manifest({ name="screenshot", inputSchema={}, annotations={ readOnlyHint=true } })
assert(ro.ms.read_only == true and ro.ms.dedup == "none" and ro.ms.policy.max_steps == 4)
assert(ro.validate_payload("") == true)
print("PASSED: test_msv2_mcp_manifest")