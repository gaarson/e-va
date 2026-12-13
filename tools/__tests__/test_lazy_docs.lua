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
local registry = require("tool_registry")
-- Helper: reset registry state between tests
local function reset_registry()
    registry.tools = {}
    registry._manifest_cache = {}
    registry._manifest_cache_key = nil
end
-- Mock ctx for execute()
local function make_ctx(agent_name, allowed_tools)
    return {
        config = {
            AGENTS = {
                [agent_name] = {
                    allowed_tools = allowed_tools or {"*"},
                    multi_stage_tools = {},
                    use_selective_multi_stage = false,
                }
            }
        }
    }
end
describe("Lazy Documentation & MCP Progressive Reveal", function()
    before_each(function()
        reset_registry()
    end)
    -- ================================================================
    -- SECTION 1: split_tool_and_args edge cases
    -- ================================================================
    describe("split_tool_and_args", function()
        it("returns (name, '') for bare tool name with no colon", function()
            local name, args = registry.split_tool_and_args("read_file")
            assert.are.equal("read_file", name)
            assert.are.equal("", args)
        end)
        it("returns (name, args) for normal call", function()
            local name, args = registry.split_tool_and_args("read_file:src/main.c")
            assert.are.equal("read_file", name)
            assert.are.equal("src/main.c", args)
        end)
        it("returns (name, '') for tool with colon but empty args", function()
            local name, args = registry.split_tool_and_args("mcp_browser:")
            assert.are.equal("mcp_browser", name)
            assert.are.equal("", args)
        end)
        it("rejects names with spaces", function()
            local name, err = registry.split_tool_and_args("bad name")
            assert.is_nil(name)
            assert.is_not_nil(err)
        end)
    end)
    -- ================================================================
    -- SECTION 2: Lazy doc for regular tools
    -- ================================================================
    describe("Lazy doc: regular tools", function()
        before_each(function()
            registry.register("read_file", "Reads a file into memory",
                "||| COMMAND |||\nread_file:path\n||| END_COMMAND |||",
                function(args, ctx, agent) return { output = "FILE CONTENT: " .. args } end,
                nil, nil, false)
        end)
        it("bare call returns [TOOL_DOCS] not execution result", function()
            local ctx = make_ctx("test_agent")
            local res = registry.execute("read_file", ctx, "test_agent")
            assert.is_not_nil(res.output:find("%[TOOL_DOCS: read_file%]"))
            assert.is_not_nil(res.output:find("%[END_TOOL_DOCS%]"))
            -- Must NOT contain execution result
            assert.is_nil(res.output:find("FILE CONTENT"))
        end)
        it("docs include description and usage", function()
            local ctx = make_ctx("test_agent")
            local res = registry.execute("read_file", ctx, "test_agent")
            assert.is_not_nil(res.output:find("Reads a file into memory"))
            assert.is_not_nil(res.output:find("read_file:path"))
        end)
        it("normal call with args executes normally (docs deferred to context)", function()
            local ctx = make_ctx("test_agent")
            local res = registry.execute("read_file:src/test.lua", ctx, "test_agent")
            -- [DOCS-LEDGER] First call returns the CLEAN payload; docs are withheld and queued for
            -- delivery through the recency block instead of being prepended to the tool output.
            assert.are.equal("FILE CONTENT: src/test.lua", res.output)
            assert.is_nil(res.output:find("%[TOOL_DOCS"))
            assert.is_not_nil(ctx.tool_docs_pending)
            assert.are.equal(1, #ctx.tool_docs_pending)
            local queued = ctx.tool_docs_pending[1]
            assert.are.equal("read_file", queued.tool)
            assert.is_not_nil(queued.doc:find("<tool_docs name=\"read_file\""))
            -- Second call: clean result only, and nothing new is queued (already seen this session)
            local res2 = registry.execute("read_file:src/other.lua", ctx, "test_agent")
            assert.are.equal("FILE CONTENT: src/other.lua", res2.output)
            assert.are.equal(1, #ctx.tool_docs_pending)
        end)
        it("no_arg_ok tool executes on bare call (no docs)", function()
            reset_registry()
            local executed = false
            registry.register("task_complete", "Signal completion",
                "",
                function(args, ctx, agent)
                    executed = true
                    return { output = "[TASK COMPLETE]" }
                end, nil, nil, true)
            local ctx = make_ctx("test_agent")
            local res = registry.execute("task_complete", ctx, "test_agent")
            assert.is_true(executed)
            assert.are.equal("[TASK COMPLETE]", res.output)
            assert.is_nil(res.output:find("%[TOOL_DOCS"))
        end)
    end)
    -- ================================================================
    -- SECTION 3: MCP parent bare call → command list
    -- ================================================================
    describe("MCP parent: bare call reveals sub-commands", function()
        before_each(function()
            -- Register a fake MCP parent with 3 sub-commands
            local mcp_commands = {
                { name = "navigate", desc = "Open URL in browser" },
                { name = "click",    desc = "Click element by selector" },
                { name = "screenshot", desc = "Take a screenshot" },
            }
            registry.register("mcp_browser", "[MCP Server] browser - call bare to list commands",
                "",
                function(args, ctx, agent)
                    return { output = "[MCP] Should not reach here for bare calls." }
                end, nil, nil, false,
                { is_mcp = true, mcp_commands = mcp_commands })
            -- Register children
            registry.register("mcp_browser_navigate", "Open URL in browser",
                "Usage: mcp_browser_navigate:{\"url\": \"https://...\"}",
                function(args, ctx, agent) return { output = "NAVIGATED" } end,
                nil, nil, false, { mcp_parent = "mcp_browser" })
            registry.register("mcp_browser_click", "Click element by selector",
                "Usage: mcp_browser_click:{\"selector\": \"#btn\"}",
                function(args, ctx, agent) return { output = "CLICKED" } end,
                nil, nil, false, { mcp_parent = "mcp_browser" })
            registry.register("mcp_browser_screenshot", "Take a screenshot",
                "Usage: mcp_browser_screenshot:{\"format\": \"png\"}",
                function(args, ctx, agent) return { output = "SCREENSHOT_TAKEN" } end,
                nil, nil, false, { mcp_parent = "mcp_browser" })
        end)
        it("bare call returns [MCP_COMMANDS] with all sub-commands listed", function()
            local ctx = make_ctx("test_agent")
            local res = registry.execute("mcp_browser", ctx, "test_agent")
            assert.is_not_nil(res.output:find("%[MCP_COMMANDS: mcp_browser%]"))
            assert.is_not_nil(res.output:find("%[END_MCP_COMMANDS%]"))
            assert.is_not_nil(res.output:find("- navigate: Open URL in browser"))
            assert.is_not_nil(res.output:find("- click: Click element by selector"))
            assert.is_not_nil(res.output:find("- screenshot: Take a screenshot"))
            -- Must NOT execute the parent handler
            assert.is_nil(res.output:find("Should not reach here"))
        end)
        it("sub-command name as arg reveals child docs", function()
            local ctx = make_ctx("test_agent")
            local res = registry.execute("mcp_browser:navigate", ctx, "test_agent")
            assert.is_not_nil(res.output:find("%[TOOL_DOCS: mcp_browser_navigate%]"))
            assert.is_not_nil(res.output:find("%[END_TOOL_DOCS%]"))
            assert.is_not_nil(res.output:find("Open URL in browser"))
            -- Must NOT execute the child
            assert.is_nil(res.output:find("NAVIGATED"))
        end)
        it("unknown sub-command falls through to parent handler", function()
            local ctx = make_ctx("test_agent")
            local res = registry.execute("mcp_browser:nonexistent_cmd", ctx, "test_agent")
            -- Falls through to normal execution → parent handler returns its message
            assert.is_not_nil(res.output:find("%[MCP%]"))
        end)
        it("JSON args on parent fall through to parent handler (not sub-command match)", function()
            local ctx = make_ctx("test_agent")
            local res = registry.execute('mcp_browser:{"url":"https://x.com"}', ctx, "test_agent")
            -- Not a bare sub-command name, falls through
            assert.is_not_nil(res.output:find("%[MCP%]"))
        end)
    end)
    -- ================================================================
    -- SECTION 4: MCP child bare call → docs (not execution)
    -- ================================================================
    describe("MCP child: bare call returns docs", function()
        before_each(function()
            registry.register("mcp_browser_navigate", "Open URL in browser",
                "Arguments must be valid JSON:\n{\"url\": \"string\"}\n\nExample:\n||| COMMAND |||\nmcp_browser_navigate:{\"url\": \"https://example.com\"}\n||| END_COMMAND |||",
                function(args, ctx, agent) return { output = "NAVIGATED TO: " .. args } end,
                nil, nil, false, { mcp_parent = "mcp_browser" })
        end)
        it("bare call returns [TOOL_DOCS] with full usage", function()
            local ctx = make_ctx("test_agent")
            local res = registry.execute("mcp_browser_navigate", ctx, "test_agent")
            assert.is_not_nil(res.output:find("%[TOOL_DOCS: mcp_browser_navigate%]"))
            assert.is_not_nil(res.output:find("%[END_TOOL_DOCS%]"))
            assert.is_not_nil(res.output:find("Open URL in browser"))
            assert.is_not_nil(res.output:find("url"))
            -- Must NOT execute
            assert.is_nil(res.output:find("NAVIGATED TO"))
        end)
        it("call with JSON args executes normally (docs deferred to context)", function()
            local ctx = make_ctx("test_agent")
            local res = registry.execute('mcp_browser_navigate:{"url":"https://x.com"}', ctx, "test_agent")
            -- [DOCS-LEDGER] Clean payload only; the MCP child's docs are queued for deferred delivery.
            assert.are.equal('NAVIGATED TO: {"url":"https://x.com"}', res.output)
            assert.is_nil(res.output:find("%[TOOL_DOCS"))
            assert.are.equal(1, #ctx.tool_docs_pending)
            assert.are.equal("mcp_browser_navigate", ctx.tool_docs_pending[1].tool)
        end)
    end)
    -- ================================================================
    -- SECTION 5: Manifest generation — MCP children hidden
    -- ================================================================
    describe("Manifest: MCP children hidden, parents shown", function()
        before_each(function()
            registry.register("read_file", "Reads a file", "usage...", 
                function() return { output = "" } end, nil, nil, false)
            local mcp_commands = {
                { name = "navigate", desc = "Open URL" },
                { name = "click",    desc = "Click element" },
            }
            registry.register("mcp_browser", "[MCP Server] browser", "",
                function() return { output = "" } end, nil, nil, false,
                { is_mcp = true, mcp_commands = mcp_commands })
            registry.register("mcp_browser_navigate", "Open URL", "usage...",
                function() return { output = "" } end, nil, nil, false,
                { mcp_parent = "mcp_browser" })
            registry.register("mcp_browser_click", "Click element", "usage...",
                function() return { output = "" } end, nil, nil, false,
                { mcp_parent = "mcp_browser" })
        end)
        it("manifest shows MCP parent with [MCP] tag", function()
            local manifest = registry.generate_tool_manifest({"*"}, {})
            assert.is_not_nil(manifest:find("`mcp_browser`"))
            assert.is_not_nil(manifest:find("%[MCP%]"))
        end)
        it("manifest does NOT show MCP children individually", function()
            local manifest = registry.generate_tool_manifest({"*"}, {})
            -- Children should be absent as standalone entries
            assert.is_nil(manifest:find("`mcp_browser_navigate`"))
            assert.is_nil(manifest:find("`mcp_browser_click`"))
        end)
        it("manifest shows regular tools normally", function()
            local manifest = registry.generate_tool_manifest({"*"}, {})
            assert.is_not_nil(manifest:find("`read_file`"))
        end)
        it("manifest includes LAZY DOCUMENTATION section", function()
            local manifest = registry.generate_tool_manifest({"*"}, {})
            assert.is_not_nil(manifest:find("LAZY DOCUMENTATION"))
            assert.is_not_nil(manifest:find("NO arguments"))
        end)
        it("manifest includes COMMAND SYNTAX section", function()
            local manifest = registry.generate_tool_manifest({"*"}, {})
            assert.is_not_nil(manifest:find("COMMAND SYNTAX"))
            assert.is_not_nil(manifest:find("||| COMMAND |||"))
        end)
        it("multi-stage tools get [MS] tag in manifest", function()
            reset_registry()
            registry.register("patch", "Apply patch", "usage...",
                function() return { output = "" } end, "MS doc here", nil, false)
            local agent_cfg = { multi_stage_tools = {"patch"} }
            local manifest = registry.generate_tool_manifest({"*"}, agent_cfg)
            assert.is_not_nil(manifest:find("%`patch%` %[MS%]"))
        end)
    end)
    -- ================================================================
    -- SECTION 6: get_detailed_tool_info
    -- ================================================================
    describe("get_detailed_tool_info", function()
        before_each(function()
            registry.register("search", "Fast RipGrep search",
                "||| COMMAND |||\nsearch:pattern\n||| END_COMMAND |||",
                function() return { output = "" } end, nil, nil, false)
        end)
        it("returns formatted doc with name, desc, usage", function()
            local info = registry.get_detailed_tool_info("search", {})
            assert.is_not_nil(info:find("`search`"))
            assert.is_not_nil(info:find("Fast RipGrep search"))
            assert.is_not_nil(info:find("search:pattern"))
        end)
        it("returns nil for unknown tool", function()
            local info = registry.get_detailed_tool_info("nonexistent_tool_xyz", {})
            assert.is_nil(info)
        end)
        it("includes multi-stage doc if tool is MS", function()
            reset_registry()
            registry.register("patch", "Apply patch", "usage...",
                function() return { output = "" } end, "Custom MS behavior text", nil, false)
            local agent_cfg = { multi_stage_tools = {"patch"} }
            local info = registry.get_detailed_tool_info("patch", agent_cfg)
            assert.is_not_nil(info:find("Custom MS behavior text"))
        end)
    end)
    -- ================================================================
    -- SECTION 7: Security / edge cases
    -- ================================================================
    describe("Edge cases & security", function()
        it("unknown tool returns error message", function()
            local ctx = make_ctx("test_agent")
            local res = registry.execute("nonexistent_tool_xyz", ctx, "test_agent")
            assert.is_not_nil(res.output:find("%[ERROR%]: Unknown command"))
        end)
        it("disallowed tool returns security deny", function()
            registry.register("secret_tool", "Secret", "",
                function() return { output = "SECRET" } end, nil, nil, false)
            local ctx = make_ctx("test_agent", {"read_file"})
            local res = registry.execute("secret_tool:arg", ctx, "test_agent")
            assert.is_not_nil(res.output:find("%[SECURITY DENY%]"))
        end)
        it("malformed command (empty string) returns error", function()
            local ctx = make_ctx("test_agent")
            local res = registry.execute("", ctx, "test_agent")
            assert.is_not_nil(res.output:find("%[ERROR%]"))
        end)
        it("tool handler crash is caught and reported", function()
            registry.register("crashy_tool", "Will crash", "",
                function() error("intentional crash") end, nil, nil, false)
            local ctx = make_ctx("test_agent")
            local res = registry.execute("crashy_tool:arg", ctx, "test_agent")
            assert.is_not_nil(res.output:find("%[FATAL ERROR IN TOOL crashy_tool%]"))
        end)
        it("tool returning non-table is wrapped safely", function()
            registry.register("string_returner", "Returns string", "",
                function() return "just a string" end, nil, nil, false)
            local ctx = make_ctx("test_agent")
            local res = registry.execute("string_returner:arg", ctx, "test_agent")
            -- First call includes docs; result is still present
            assert.is_not_nil(res.output:find("just a string"))
        end)
        it("tool returning table without output field gets empty output", function()
            registry.register("no_output_tool", "No output", "",
                function() return { signal = "done" } end, nil, nil, false)
            local ctx = make_ctx("test_agent")
            local res = registry.execute("no_output_tool:arg", ctx, "test_agent")
            -- [DOCS-LEDGER] Output stays empty (docs are deferred, not prepended); signal preserved.
            assert.are.equal("done", res.signal)
            assert.are.equal("", res.output)
            assert.is_nil(res.output:find("%[TOOL_DOCS"))
        end)
    end)
    -- ================================================================
    -- SECTION 8: MCP with prefix-based allowed_tools
    -- ================================================================
    describe("MCP prefix-based tool authorization", function()
        before_each(function()
            registry.register("mcp_browser", "[MCP Server] browser", "",
                function() return { output = "" } end, nil, nil, false,
                { is_mcp = true, mcp_commands = { { name = "navigate", desc = "Open URL" } } })
            registry.register("mcp_browser_navigate", "Open URL", "usage...",
                function(args) return { output = "NAV:" .. args } end, nil, nil, false,
                { mcp_parent = "mcp_browser" })
        end)
        it("prefix 'mcp_browser*' allows both parent and children", function()
            local ctx = make_ctx("test_agent", {"mcp_browser*"})
            -- Parent bare call works
            local res1 = registry.execute("mcp_browser", ctx, "test_agent")
            assert.is_not_nil(res1.output:find("%[MCP_COMMANDS"))
            -- Child with args works (first call includes docs)
            local res2 = registry.execute('mcp_browser_navigate:{"url":"x"}', ctx, "test_agent")
            assert.is_not_nil(res2.output:find('NAV:{"url":"x"}'))
        end)
        it("specific tool name allows only that tool", function()
            local ctx = make_ctx("test_agent", {"mcp_browser_navigate"})
            -- Parent is denied
            local res1 = registry.execute("mcp_browser", ctx, "test_agent")
            assert.is_not_nil(res1.output:find("%[SECURITY DENY%]"))
            -- Child is allowed (first call includes docs)
            local res2 = registry.execute('mcp_browser_navigate:{"url":"x"}', ctx, "test_agent")
            assert.is_not_nil(res2.output:find('NAV:{"url":"x"}'))
        end)
    end)
    -- ================================================================
    -- SECTION 9: REGRESSION TESTS for FIX1..FIX5
    -- ================================================================
    describe("Regression: first-call docs scoping, persistence & cache invalidation", function()
        before_each(function()
            reset_registry()
            registry.register("read_file", "Reads a file into memory",
                "||| COMMAND |||\nread_file:path\n||| END_COMMAND |||",
                function(args) return { output = "FILE CONTENT: " .. args } end,
                nil, nil, false)
        end)
        -- Helper: ctx carrying TWO agents so per-agent scoping can be observed
        local function make_multi_ctx()
            return {
                config = {
                    AGENTS = {
                        ARCHITECT = { allowed_tools = {"*"}, multi_stage_tools = {}, use_selective_multi_stage = false },
                        CODER     = { allowed_tools = {"*"}, multi_stage_tools = {}, use_selective_multi_stage = true },
                    }
                }
            }
        end
        it("FIX1: first-call docs are queued once PER AGENT, not globally", function()
            local ctx = make_multi_ctx()
            -- ARCHITECT first call → clean output, doc queued for ARCHITECT
            local a1 = registry.execute("read_file:a.lua", ctx, "ARCHITECT")
            assert.are.equal("FILE CONTENT: a.lua", a1.output)
            -- CODER first call → MUST also be queued (independent per-agent scoping)
            local c1 = registry.execute("read_file:b.lua", ctx, "CODER")
            assert.are.equal("FILE CONTENT: b.lua", c1.output)
            local pending = rawget(ctx, "tool_docs_pending")
            assert.is_table(pending)
            assert.are.equal(2, #pending)
            -- Second call per agent → clean result and NO new queue entry (already seen)
            local a2 = registry.execute("read_file:c.lua", ctx, "ARCHITECT")
            assert.are.equal("FILE CONTENT: c.lua", a2.output)
            local c2 = registry.execute("read_file:d.lua", ctx, "CODER")
            assert.are.equal("FILE CONTENT: d.lua", c2.output)
            assert.are.equal(2, #rawget(ctx, "tool_docs_pending"))
        end)
        it("FIX1: nested tracking table is keyed agent -> tool", function()
            local ctx = make_multi_ctx()
            registry.execute("read_file:a.lua", ctx, "ARCHITECT")
            local seen = rawget(ctx, "_tools_first_call_seen")
            assert.is_table(seen)
            assert.is_table(seen.ARCHITECT)
            -- [DOCS-LEDGER] Ledger values are now structured entries, not booleans.
            local entry = seen.ARCHITECT.read_file
            assert.is_table(entry)
            assert.are.equal("read_file", entry.tool)
            assert.are.equal("ARCHITECT", entry.agent)
            assert.is_true(entry.queued)
        end)
        it("FIX1: nil agent_name is handled defensively via _default bucket", function()
            local ctx = make_multi_ctx()
            -- NOTE: Lua forbids ASSIGNING a nil key (t[nil] = v), but READING t[nil] is legal.
            -- A metatable __index supplies the config for the nil agent name, so execute() can
            -- reach the first-call docs block with agent_name == nil and must bucket it as _default.
            ctx.config.AGENTS = setmetatable({}, {
                __index = function() return { allowed_tools = {"*"}, multi_stage_tools = {} } end
            })
            local res = registry.execute("read_file:a.lua", ctx, nil)
            -- [DOCS-LEDGER] Clean output; the doc is queued under the _default bucket instead.
            assert.are.equal("FILE CONTENT: a.lua", res.output)
            local seen = rawget(ctx, "_tools_first_call_seen")
            assert.is_table(seen._default)
            assert.is_true(seen._default.read_file.queued)
        end)
        it("FIX1: reset_first_call_docs clears state so docs are queued again", function()
            local ctx = make_multi_ctx()
            registry.execute("read_file:a.lua", ctx, "ARCHITECT")
            assert.are.equal("FILE CONTENT: b.lua", registry.execute("read_file:b.lua", ctx, "ARCHITECT").output)
            -- Already seen → nothing new queued on a third call
            assert.are.equal(1, #rawget(ctx, "tool_docs_pending"))
            registry.reset_first_call_docs(ctx)
            -- Reset wipes both the ledger and the queue, so the next call re-queues the doc.
            assert.are.equal(0, #rawget(ctx, "tool_docs_pending"))
            local again = registry.execute("read_file:c.lua", ctx, "ARCHITECT")
            assert.are.equal("FILE CONTENT: c.lua", again.output)
            assert.are.equal(1, #rawget(ctx, "tool_docs_pending"))
        end)
        it("FIX1: reset_first_call_docs is a no-op on non-table input", function()
            assert.has_no.errors(function() registry.reset_first_call_docs(nil) end)
            assert.has_no.errors(function() registry.reset_first_call_docs("not a table") end)
        end)
        it("FIX3: registering a new tool invalidates the cached manifest", function()
            local before = registry.generate_tool_manifest({"*"}, {})
            assert.is_nil(before:find("`zz_dummy_test_tool`"))
            registry.register("zz_dummy_test_tool", "Dummy test tool", "usage...",
                function() return { output = "DUMMY" } end, nil, nil, false)
            local after = registry.generate_tool_manifest({"*"}, {})
            assert.is_not_nil(after:find("`zz_dummy_test_tool`"))
        end)
        it("FIX3: cache key encodes the selective multi-stage flag", function()
            registry.generate_tool_manifest({"*"}, { use_selective_multi_stage = false })
            local key_a = registry._manifest_cache_key
            registry.generate_tool_manifest({"*"}, { use_selective_multi_stage = true })
            local key_b = registry._manifest_cache_key
            assert.is_not_equal(key_a, key_b)
        end)
        it("FIX5: manifest documents first-call auto-docs and no_arg_ok semantics", function()
            local manifest = registry.generate_tool_manifest({"*"}, {})
            assert.is_not_nil(manifest:find("FIRST real invocation"))
            assert.is_not_nil(manifest:find("never auto%-print docs"))
        end)
        after_each(function()
            -- Do not leak the dummy tool into other test blocks
            registry.tools["zz_dummy_test_tool"] = nil
            registry.clear_manifest_cache()
        end)
    end)
    describe("Regression: FIX1 snapshot persistence of first-call docs", function()
        it("tools_first_call_seen survives a snapshot round-trip", function()
            local state = require("context.state")
            local src = { _tools_first_call_seen = { ARCHITECT = { read_file = true } } }
            local json_str = state.snapshot(src)
            assert.is_string(json_str)
            local dst = {}
            state.load_from_snapshot(dst, json_str)
            assert.is_table(dst._tools_first_call_seen)
            assert.is_table(dst._tools_first_call_seen.ARCHITECT)
            assert.is_true(dst._tools_first_call_seen.ARCHITECT.read_file)
        end)
    end)
    -- ================================================================
    -- SECTION 10: [MS-SHORTFORM] manifest override for first_line MS tools
    -- ================================================================
    describe("MS short-form manifest", function()
        -- Stub mimicking tools/create_file.lua: a first_line MS tool whose manifest
        -- args_format advertises the FULL content form.
        local FULL_FORM_FMT = "raw: <path> on the first line, then the full file content verbatim"
        local function register_stub()
            registry.register("create_file", "Creates a new file", "usage...",
                function() return { output = "" } end, "MS doc here",
                { args_format = FULL_FORM_FMT, ms = { target = "first_line" } }, false)
        end
        -- Pull the single manifest line belonging to a tool.
        local function manifest_line(manifest, tool_name)
            for line in manifest:gmatch("[^\n]+") do
                if line:find("`" .. tool_name .. "`", 1, true) then return line end
            end
            return nil
        end
        it("declares the short form for a first_line MS tool", function()
            register_stub()
            local manifest = registry.generate_tool_manifest({"*"}, { multi_stage_tools = {"create_file"} })
            assert.is_not_nil(manifest:find("SHORT FORM REQUIRED", 1, true))
            assert.is_not_nil(manifest:find("create_file:<path>", 1, true))
            local line = manifest_line(manifest, "create_file")
            assert.is_not_nil(line)
            assert.is_not_nil(line:find("SHORT FORM REQUIRED", 1, true))
        end)
        it("does NOT advertise the full content form for an MS tool", function()
            register_stub()
            local manifest = registry.generate_tool_manifest({"*"}, { multi_stage_tools = {"create_file"} })
            local line = manifest_line(manifest, "create_file")
            assert.is_not_nil(line)
            assert.is_nil(line:find("full file content verbatim", 1, true))
        end)
        it("still prints the full form for a NON-MS tool", function()
            register_stub()
            -- Empty agent_cfg => is_ms is false => the override must NOT fire.
            local manifest = registry.generate_tool_manifest({"*"}, {})
            local line = manifest_line(manifest, "create_file")
            assert.is_not_nil(line)
            assert.is_not_nil(line:find(FULL_FORM_FMT, 1, true))
            assert.is_nil(line:find("SHORT FORM REQUIRED", 1, true))
        end)
        it("manifest carries the MULTI-STAGE TOOLS legend", function()
            register_stub()
            local manifest = registry.generate_tool_manifest({"*"}, { multi_stage_tools = {"create_file"} })
            assert.is_not_nil(manifest:find("### MULTI-STAGE TOOLS", 1, true))
            assert.is_not_nil(manifest:find("SHORT-FORM declaration", 1, true))
        end)
    end)
    -- ================================================================
    -- SECTION 11: [MS-LEGEND-GATE] legend renders ONLY for agents that have an MS tool
    -- ================================================================
    describe("MS legend gating", function()
        local function register_plain()
            registry.register("read_file", "Reads a file", "usage...",
                function() return { output = "" } end, nil, nil, false)
            registry.register("create_file", "Creates a file", "usage...",
                function() return { output = "" } end, "MS doc here",
                { args_format = "raw: <path>", ms = { target = "first_line" } }, false)
        end
        it("omits the legend when the agent has no multi-stage tool", function()
            register_plain()
            -- ARCHITECT-shaped config: allowed but NOT multi-stage.
            local manifest = registry.generate_tool_manifest({"*"}, {})
            assert.is_nil(manifest:find("### MULTI-STAGE TOOLS", 1, true))
        end)
        it("renders the legend when an MS tool is configured", function()
            register_plain()
            local manifest = registry.generate_tool_manifest({"*"}, { multi_stage_tools = {"create_file"} })
            assert.is_not_nil(manifest:find("### MULTI-STAGE TOOLS", 1, true))
            assert.is_not_nil(manifest:find("SHORT-FORM declaration", 1, true))
        end)
        it("keeps the legend text word-for-word after the move", function()
            register_plain()
            local manifest = registry.generate_tool_manifest({"*"}, { multi_stage_tools = {"create_file"} })
            assert.is_not_nil(manifest:find("For patch and create_file the SHORT FORM IS THE REQUIRED FORM.", 1, true))
            assert.is_not_nil(manifest:find("Declare the bare tool name to re-read its docs.", 1, true))
        end)
        after_each(function()
            registry.clear_manifest_cache()
        end)
    end)
    -- ================================================================
    -- SECTION 12: [MS-OVERWRITE-GUARD] create_file refuses to clobber an existing file
    -- ================================================================
    describe("create_file overwrite guard", function()
        local SCRATCH = "/tmp/e_va_overwrite_guard_scratch"
        local real_create_file
        -- The file-level mocks above supply ONLY trim(); the real tool needs the genuine utils.
        -- Load it once against the real module, then restore the mock so every sibling block
        -- keeps seeing exactly what it saw before this describe ran.
        local function load_real_tool()
            if real_create_file then return real_create_file end
            local saved_preload = package.preload["utils"]
            local saved_loaded = package.loaded["utils"]
            package.preload["utils"] = nil
            package.loaded["utils"] = nil
            local ok, mod = pcall(require, "tools.create_file")
            package.loaded["utils"] = saved_loaded
            package.preload["utils"] = saved_preload
            -- The module exports { register = register }; the handler is handed INWARD to
            -- registry.register(name, desc, usage, handler, ...). Capture it via a fake registry.
            if ok and type(mod) == "table" and type(mod.register) == "function" then
                mod.register({ register = function(_name, _desc, _usage, handler)
                    real_create_file = handler
                end })
            end
            return real_create_file
        end
        local function write_scratch(rel, content)
            local f = io.open(SCRATCH .. "/" .. rel, "w")
            assert.is_not_nil(f)
            f:write(content)
            f:close()
        end
        local function read_scratch(rel)
            local f = io.open(SCRATCH .. "/" .. rel, "r")
            if not f then return nil end
            local c = f:read("*a")
            f:close()
            return c
        end
        local function make_ctx(allow_overwrite)
            return {
                config = { PROJECT_ROOT = SCRATCH, ALLOW_EXISTING_FILE_OVERWRITE = allow_overwrite },
                knowledge_base = {},
                file_states = {},
                add_file = function() end,
            }
        end
        before_each(function()
            os.execute("rm -rf " .. SCRATCH)
            os.execute("mkdir -p " .. SCRATCH)
        end)
        after_each(function()
            os.execute("rm -rf " .. SCRATCH)
        end)
        it("DENIES and leaves the file byte-identical when it already exists", function()
            local exec = load_real_tool()
            assert.is_not_nil(exec)
            write_scratch("existing.lua", "ORIGINAL CONTENT\n")
            local res = exec("existing.lua\nOVERWRITTEN BY WORKER\n", make_ctx(false), "CODER")
            assert.equals("DENIED", res.signal)
            assert.is_not_nil(res.output:find("already exists", 1, true))
            assert.is_not_nil(res.output:find("patch:existing.lua", 1, true))
            assert.equals("ORIGINAL CONTENT\n", read_scratch("existing.lua"))
        end)
        it("writes through when ALLOW_EXISTING_FILE_OVERWRITE is true", function()
            local exec = load_real_tool()
            assert.is_not_nil(exec)
            write_scratch("existing.lua", "ORIGINAL CONTENT\n")
            local res = exec("existing.lua\nNEW CONTENT\n", make_ctx(true), "CODER")
            assert.equals("MUTATION_SUCCESS", res.signal)
            -- The handler splits args on newlines and rejoins, so the trailing blank line is dropped.
            assert.equals("NEW CONTENT", read_scratch("existing.lua"))
        end)
        it("still creates a brand-new file with the guard armed", function()
            local exec = load_real_tool()
            assert.is_not_nil(exec)
            local res = exec("brand_new.lua\nreturn {}\n", make_ctx(false), "CODER")
            assert.equals("MUTATION_SUCCESS", res.signal)
            assert.equals("return {}", read_scratch("brand_new.lua"))
        end)
        -- [MS-OVERWRITE-GUARD/provenance] Regression lock. The MS review loop returns to
        -- generate->execute with the SAME payload on a REVISE verdict, so a guard that keys purely
        -- on "file exists" DENIES the second iteration of a file its own predecessor just created.
        -- A file this session CREATED is our artifact and must stay writable.
        it("rewrites a file this session created (REVISE loop)", function()
            local exec = load_real_tool()
            assert.is_not_nil(exec)
            local ctx = make_ctx(false)
            local first = exec("revise.lua\nreturn 1\n", ctx, "CODER")
            assert.equals("MUTATION_SUCCESS", first.signal)
            -- Second iteration: same tool, same path, same ctx => file_states says CREATED.
            local second = exec("revise.lua\nreturn 2\n", ctx, "CODER")
            assert.equals("MUTATION_SUCCESS", second.signal)
            assert.equals("return 2", read_scratch("revise.lua"))
        end)
        it("does NOT treat a merely-READ file as ours", function()
            local exec = load_real_tool()
            assert.is_not_nil(exec)
            write_scratch("tracked.lua", "TRACKED\n")
            local ctx = make_ctx(false)
            ctx.file_states["tracked.lua"] = "READ"
            local res = exec("tracked.lua\nCLOBBERED\n", ctx, "CODER")
            assert.equals("DENIED", res.signal)
            assert.equals("TRACKED\n", read_scratch("tracked.lua"))
        end)
    end)
    -- ================================================================
    -- SECTION 13: [MS-DENIAL-VISIBLE] a security denial MUST score as failure
    -- ================================================================
    -- Both file tools answer a refusal with signal='DENIED' and output starting '[SECURITY DENY]'.
    -- multi_stage_executor/result_ingest.lua detect_failure only tests FAILURE/ERROR, so the tool's
    -- OWN classify hook is the only place that can catch it. Without the check the MS lane reported
    -- a REFUSED write as a successful creation and the agent proceeded on a false belief.
    -- These specs exercise the REAL manifest functions, never a copy.
    describe("MS lane classifies a security denial as failure", function()
        local real_manifests
        -- The file-level mocks above supply ONLY trim(); the real tools need the genuine utils.
        -- Load both modules against the real implementation once, then restore the mock so every
        -- sibling block keeps seeing exactly what it saw before this describe ran.
        local function load_real_manifests()
            if real_manifests then return real_manifests end
            local saved_preload = package.preload["utils"]
            local saved_loaded = package.loaded["utils"]
            package.preload["utils"] = nil
            package.loaded["utils"] = nil
            local mods = {}
            for _, name in ipairs({ "tools.create_file", "tools.patch" }) do
                package.loaded[name] = nil
                local ok, mod = pcall(require, name)
                mods[name] = ok and mod or nil
            end
            package.loaded["utils"] = saved_loaded
            package.preload["utils"] = saved_preload
            -- Each module exports { register = register }; the manifest is handed INWARD as the 6th
            -- positional argument of registry.register(name, desc, usage, handler, ms_doc, manifest).
            real_manifests = {}
            for _, name in ipairs({ "tools.create_file", "tools.patch" }) do
                local mod = mods[name]
                if mod and type(mod.register) == "function" then
                    local short = name:match("tools%.(.+)$")
                    mod.register({ register = function(_n, _d, _u, _h, _ms, manifest)
                        real_manifests[short] = manifest
                    end })
                end
            end
            return real_manifests
        end
        local OVERWRITE_DENY = "[SECURITY DENY]: 'x.lua' already exists. create_file refuses to overwrite. Use patch:x.lua to modify it, or read_file first to inspect it."
        local JAIL_DENY = "\n[SECURITY DENY]: path '../x.lua' escapes PROJECT_ROOT."
        local SUCCESS = "\n[SUCCESS]: Created file x.lua (12 bytes)."
        before_each(function()
            load_real_manifests()
            assert.is_not_nil(real_manifests.create_file)
            assert.is_not_nil(real_manifests.patch)
        end)
        after_each(function()
            -- Do not leak the real tools into sibling blocks.
            registry.tools["create_file"] = nil
            registry.tools["patch"] = nil
            registry.clear_manifest_cache()
            -- busted runs every test file in ONE process, and patcher/__tests__/test_patcher.lua
            -- requires tools.patch itself. Drop the module cache entries this block populated so a
            -- later file re-resolves them under whatever preloads IT installed, rather than inheriting
            -- the real utils captured here. real_manifests stays valid: classify closes over nothing.
            package.loaded["tools.create_file"] = nil
            package.loaded["tools.patch"] = nil
        end)
        it("(a) create_file: an overwrite refusal is a FAILURE", function()
            local ok, verdict, err = pcall(real_manifests.create_file.classify,
                { output = OVERWRITE_DENY, signal = "DENIED" })
            assert.is_true(ok)
            assert.is_false(verdict)
            assert.is_not_nil(err:find("Security denial", 1, true))
        end)
        it("(b) create_file: a path-jail refusal is a FAILURE", function()
            local ok, verdict = pcall(real_manifests.create_file.classify,
                { output = JAIL_DENY, signal = "DENIED" })
            assert.is_true(ok)
            assert.is_false(verdict)
        end)
        it("(b) patch: a path-jail refusal is a FAILURE", function()
            local ok, verdict = pcall(real_manifests.patch.classify,
                { output = JAIL_DENY, signal = "DENIED" })
            assert.is_true(ok)
            assert.is_false(verdict)
        end)
        it("(c) NEGATIVE CONTROL: an ordinary success still classifies as success", function()
            local ok_c, verdict_c = pcall(real_manifests.create_file.classify,
                { output = SUCCESS, signal = "MUTATION_SUCCESS" })
            assert.is_true(ok_c)
            assert.is_true(verdict_c)
            local ok_p, verdict_p = pcall(real_manifests.patch.classify,
                { output = "\n[SUCCESS]: Applied 1 patch block(s) to a.lua.", signal = "MUTATION_SUCCESS" })
            assert.is_true(ok_p)
            assert.is_true(verdict_p)
        end)
        it("(c) NEGATIVE CONTROL: pre-existing failure branches still fire", function()
            local ok, verdict = pcall(real_manifests.patch.classify,
                { output = "\n[PATCH FAILED]: no match", signal = "FAILURE" })
            assert.is_true(ok)
            assert.is_false(verdict)
        end)
        it("(d) end-to-end: registry.classify_result sees the denial", function()
            -- classify_result is what result_ingest.detect_failure actually calls.
            registry.register("create_file", "Creates a file", "usage...",
                function() return { output = "" } end, nil, real_manifests.create_file, false)
            local ok, verdict = pcall(registry.classify_result, "create_file",
                { output = OVERWRITE_DENY, signal = "DENIED" })
            assert.is_true(ok)
            assert.is_false(verdict)
        end)
        it("(d) end-to-end: classify_result still passes an ordinary success", function()
            registry.register("create_file", "Creates a file", "usage...",
                function() return { output = "" } end, nil, real_manifests.create_file, false)
            local ok, verdict = pcall(registry.classify_result, "create_file",
                { output = SUCCESS, signal = "MUTATION_SUCCESS" })
            assert.is_true(ok)
            assert.is_true(verdict)
        end)
    end)
end)
