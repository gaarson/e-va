-- Busted: writes confined to PROJECT_ROOT; whitelist honored; DENIED signal.
local registry = require("tool_registry")
require("tools").init({ PROJECT_ROOT = ".", LIMITS = {}, CONTEXT_FLOW = {}, CREATE_BACKUPS = false })

local function ctx_for(dir, allow)
    local ctx = {
        config = {
            PROJECT_ROOT = dir,
            CREATE_BACKUPS = false,
            ALLOW_ABSOLUTE_PATHS = allow,
            AGENTS = { A = { allowed_tools = { "*" } } }
        },
        knowledge_base = {},
        file_states = {}
    }
    function ctx:add_file(p, c) self.knowledge_base[p] = c end
    function ctx:squash_last_mutation() end
    function ctx:add_tool_output() end
    function ctx:mark_file_mutated() end
    return ctx
end

describe("MSV6 path jail", function()
    local dir
    before_each(function()
        dir = os.tmpname()
        os.remove(dir)
        os.execute("mkdir -p '" .. dir .. "'")
    end)
    after_each(function()
        os.execute("rm -rf '" .. dir .. "'")
    end)

    it("create_file absolute outside root is DENIED", function()
        local ctx = ctx_for(dir)
        local res = registry.execute("create_file:/tmp/eva_evil_test.txt\nx\n", ctx, "A")
        assert.equals("DENIED", res.signal)
        assert.is_truthy(res.output:find("escapes PROJECT_ROOT", 1, true))
    end)

    it("create_file ../ escape is DENIED", function()
        local ctx = ctx_for(dir)
        local res = registry.execute("create_file:../evil.txt\nx\n", ctx, "A")
        assert.equals("DENIED", res.signal)
    end)

    it("relative path inside root works", function()
        local ctx = ctx_for(dir)
        local res = registry.execute("create_file:ok.txt\nhello\n", ctx, "A")
        assert.is_truthy(res.output:find("SUCCESS", 1, true))
    end)

    it("whitelisted absolute path works", function()
        local sub = dir .. "/allowed"
        os.execute("mkdir -p '" .. sub .. "'")
        local ctx = ctx_for(dir, { sub })
        local res = registry.execute("create_file:" .. sub .. "/a.txt\nhi\n", ctx, "A")
        assert.is_truthy(res.output:find("SUCCESS", 1, true))
    end)

    it("patch outside root is DENIED", function()
        local ctx = ctx_for(dir)
        -- Create a file inside root first so patch can find it
        registry.execute("create_file:target.txt\nhello\n", ctx, "A")
        local res = registry.execute("patch:/tmp/eva_evil_patch.txt\n<<<<<<< SEARCH\na\n=======\nb\n>>>>>>> REPLACE", ctx, "A")
        assert.equals("DENIED", res.signal)
    end)
end)