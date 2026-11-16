-- Standalone: MCP_POLICY overrides derive correct episode policy.
package.preload["ipc_mcp"] = function() return { spawn_mcp = function() return {} end } end
local mcp = require("tools.mcp_client")
local schema = { name = "navigate", inputSchema = { type = "object", required = { "url" }, properties = { url = { type = "string" } } } }
local base = mcp.build_manifest(schema)
assert(base.ms.read_only == false and base.ms.policy.max_steps == 1, "FAIL: default mutating policy")
local ro = mcp.build_manifest(schema, { read_only = true })
assert(ro.ms.read_only == true, "FAIL: read_only override")
assert(ro.ms.dedup == "none", "FAIL: read_only must imply dedup none")
assert(ro.ms.policy.max_steps == 4, "FAIL: read_only must imply max_steps 4")
assert(ro.is_mutation == false, "FAIL: is_mutation must follow override")
local hitl = mcp.build_manifest(schema, { hitl_on_mutate = true })
assert(hitl.ms.policy.hitl_on_mutate == true, "FAIL: hitl override")
local noretry = mcp.build_manifest(schema, { retry_on_fail = false, max_steps = 6 })
assert(noretry.ms.policy.retry_on_fail == false, "FAIL: retry override")
assert(noretry.ms.policy.max_steps == 6, "FAIL: max_steps override")
print("PASSED: test_mcp_policy_overrides")