-- Tests for context/environment.lua — the single source of truth for ENVIRONMENT facts.
-- All external probes are stubbed via env.probe so the suite is deterministic and spawns no processes.
local env = require("context.environment")

--- Minimal ctx stub shaped like a real ContextFlow (see tools/__tests__/test_context_improvements.lua).
local function make_ctx(overrides)
    overrides = overrides or {}
    return {
        config = overrides.config or { PROJECT_ROOT = ".", ENV_TTL_SECONDS = 60 },
        current_turn = overrides.current_turn or 1,
    }
end

--- Replace the probe seams for the duration of one test; always restored.
local function with_probes(probes, fn)
    local saved_popen, saved_exists = env.probe.popen, env.probe.exists
    env.probe.popen = probes.popen or saved_popen
    env.probe.exists = probes.exists or saved_exists
    local ok, err = pcall(fn)
    env.probe.popen, env.probe.exists = saved_popen, saved_exists
    if not ok then error(err) end
end

describe("context.environment static_facts", function()
    it("resolves PROJECT_ROOT='.' to an absolute path", function()
        with_probes({ popen = function(cmd) return "/abs/project\n" end }, function()
            local facts = env.static_facts(make_ctx())
            assert.is_truthy(facts.project_root:sub(1, 1) == "/", "root must be absolute")
            assert.equals("/abs/project", facts.project_root)
        end)
    end)

    it("returns the RAW value untouched when resolution fails (no guessing)", function()
        with_probes({ popen = function() return nil end }, function()
            local facts = env.static_facts(make_ctx({ config = { PROJECT_ROOT = "weird_root" } }))
            assert.equals("weird_root", facts.project_root)
        end)
    end)

    it("strips trailing slashes from an absolute root", function()
        local facts = env.static_facts(make_ctx({ config = { PROJECT_ROOT = "/abs/root//" } }))
        assert.equals("/abs/root", facts.project_root)
    end)

    it("caches: a second call spawns no external processes", function()
        local calls = 0
        with_probes({
            popen = function() calls = calls + 1; return "/abs/project\ntrue\n" end,
            exists = function() return true end,
        }, function()
            local ctx = make_ctx()
            local first = env.static_facts(ctx)
            local after_first = calls
            assert.is_truthy(after_first > 0, "first call must probe")
            local second = env.static_facts(ctx)
            assert.equals(0, calls - after_first, "cached call must not spawn processes")
            assert.is_same(first, second, "cache must return the identical table")
        end)
    end)

    it("invalidates the cache when PROJECT_ROOT changes", function()
        with_probes({ popen = function(cmd) return "/abs/project\ntrue\n" end }, function()
            local ctx = make_ctx()
            env.static_facts(ctx)
            ctx.config.PROJECT_ROOT = "/other/root"
            local facts = env.static_facts(ctx)
            assert.equals("/other/root", facts.project_root)
        end)
    end)

    it("reports runtime version and busted availability", function()
        with_probes({ popen = function() return "true\n" end, exists = function(p) return p:find("busted") ~= nil end }, function()
            local facts = env.static_facts(make_ctx())
            assert.equals(_VERSION, facts.runtime)
            assert.is_true(facts.busted)
        end)
    end)

    it("omits TEST_COMMAND when the script does not exist on disk", function()
        with_probes({ popen = function() return "true\n" end, exists = function() return false end }, function()
            local ctx = make_ctx({ config = { PROJECT_ROOT = "/abs/project", TEST_COMMAND = "./run_tests.sh" } })
            assert.is_nil(env.static_facts(ctx).test_command)
        end)
    end)

    it("advertises TEST_COMMAND only when the path exists", function()
        with_probes({ popen = function() return "true\n" end, exists = function(p) return p:find("run_tests.sh") ~= nil end }, function()
            local ctx = make_ctx({ config = { PROJECT_ROOT = "/abs/project", TEST_COMMAND = "./run_tests.sh" } })
            assert.equals("./run_tests.sh", env.static_facts(ctx).test_command)
        end)
    end)

    it("never raises and degrades to an empty fact set when probes explode", function()
        with_probes({ popen = function() error("popen unavailable") end, exists = function() error("nope") end }, function()
            local facts = env.static_facts(make_ctx())
            assert.is_table(facts)
            assert.is_nil(facts.project_root)
        end)
    end)

    it("tolerates a nil ctx without raising", function()
        with_probes({ popen = function() return "true\n" end }, function()
            assert.is_table(env.static_facts(nil))
        end)
    end)
end)

describe("context.environment git absence", function()
    it("leaves git nil when the probe is unavailable, and render says nothing about git", function()
        with_probes({ popen = function() return nil end, exists = function() return false end }, function()
            local ctx = make_ctx({ config = { PROJECT_ROOT = "/abs/project" } })
            assert.is_nil(env.static_facts(ctx).git)
            local block = env.render(ctx) or ""
            assert.is_nil(block:lower():find("git", 1, true), "must not mention git at all")
            -- Critically: it must NOT claim the repository is absent either.
            assert.is_nil(block:lower():find("not a git", 1, true))
        end)
    end)

    it("omits the 'Git repository' line when git is false", function()
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "false\n" end
            return nil
        end, exists = function() return false end }, function()
            local block = env.render(make_ctx({ config = { PROJECT_ROOT = "/abs/project" } })) or ""
            assert.is_nil(block:find("Git repository", 1, true))
        end)
    end)

    it("states 'Git repository: yes' only when positively confirmed", function()
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "true\n" end
            return nil
        end }, function()
            local block = env.render(make_ctx({ config = { PROJECT_ROOT = "/abs/project" } })) or ""
            assert.is_truthy(block:find("Git repository: yes", 1, true))
        end)
    end)

    it("falls back to the .git marker when the git probe is unavailable", function()
        with_probes({ popen = function() return nil end, exists = function(p) return p:find("%.git") ~= nil end }, function()
            local facts = env.static_facts(make_ctx({ config = { PROJECT_ROOT = "/abs/project" } }))
            assert.is_true(facts.git)
        end)
    end)
end)

describe("context.environment volatile_facts", function()
    it("returns branch and dirty count tagged with the turn", function()
        local n = 0
        with_probes({ popen = function(cmd)
            if cmd:find("abbrev%-ref") then return "main\n" end
            n = n + 1
            return "3\n"
        end }, function()
            local ctx = make_ctx({ current_turn = 7 })
            assert.equals("git: branch=main, dirty=3 (as of turn 7)", env.volatile_line(ctx))
        end)
    end)

    it("returns an empty string when git is unavailable — never 'not a git repository'", function()
        with_probes({ popen = function() return nil end, exists = function() return false end }, function()
            local ctx = make_ctx()
            assert.equals("", env.volatile_facts(ctx))
            assert.equals("", env.volatile_line(ctx))
        end)
    end)

    it("caches within a turn: repeated calls spawn no processes", function()
        local calls = 0
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "true\n" end
            calls = calls + 1
            if cmd:find("abbrev%-ref") then return "main\n" end
            return "0\n"
        end }, function()
            local ctx = make_ctx({ config = { PROJECT_ROOT = "/abs/project", ENV_TTL_SECONDS = 60 } })
            env.volatile_facts(ctx)
            local after_first = calls
            env.volatile_facts(ctx)
            env.volatile_facts(ctx)
            assert.equals(0, calls - after_first, "same turn must not re-probe")
        end)
    end)

    -- Both caps are enforced: "at most once per turn" is a HARD cap that short-circuits before the
    -- TTL check, so within one turn nothing is ever re-probed. The TTL therefore only gates work
    -- across turns: a new turn still needs an expired cache to justify another process spawn.
    it("respects the TTL across turns: a fresh cache suppresses recompute on a new turn", function()
        local calls = 0
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "true\n" end
            calls = calls + 1
            if cmd:find("abbrev%-ref") then return "main\n" end
            return "0\n"
        end }, function()
            local ctx = make_ctx({ config = { PROJECT_ROOT = "/abs/project", ENV_TTL_SECONDS = 60 } })
            env.volatile_facts(ctx)
            local after_first = calls
            ctx.current_turn = 2 -- new turn, but the cache is still inside the TTL window
            env.volatile_facts(ctx)
            assert.equals(0, calls - after_first, "TTL must suppress re-probing on a fresh cache")
        end)
    end)
    it("recomputes on a new turn once the TTL has elapsed", function()
        local calls = 0
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "true\n" end
            calls = calls + 1
            if cmd:find("abbrev%-ref") then return "main\n" end
            return "0\n"
        end }, function()
            local ctx = make_ctx({ config = { PROJECT_ROOT = "/abs/project", ENV_TTL_SECONDS = 60 } })
            env.volatile_facts(ctx)
            local after_first = calls
            -- New turn AND an expired cache: both conditions must hold to re-probe.
            ctx.current_turn = 2
            rawget(ctx, "_env_volatile").ts = os.time() - 120
            env.volatile_facts(ctx)
            assert.is_truthy(calls > after_first, "expired TTL on a new turn must trigger a recompute")
        end)
    end)
    it("falls back to a positive TTL for invalid configured values (0 is not honoured)", function()
        local calls = 0
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "true\n" end
            calls = calls + 1
            if cmd:find("abbrev%-ref") then return "main\n" end
            return "0\n"
        end }, function()
            local ctx = make_ctx({ config = { PROJECT_ROOT = "/abs/project", ENV_TTL_SECONDS = 0 } })
            env.volatile_facts(ctx)
            local after_first = calls
            assert.is_table(rawget(ctx, "_env_volatile"))
            -- A zero TTL would re-probe every turn; the fallback must keep it suppressed.
            ctx.current_turn = 2
            env.volatile_facts(ctx)
            assert.equals(0, calls - after_first, "invalid TTL must fall back to 60s, not 0")
        end)
    end)

    it("never claims a branch when git prints the detached HEAD marker", function()
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "true\n" end
            if cmd:find("abbrev%-ref") then return "HEAD\n" end
            return "0\n"
        end }, function()
            local ctx = make_ctx({ config = { PROJECT_ROOT = "/abs/project" } })
            assert.equals("", env.volatile_line(ctx))
        end)
    end)

    it("tolerates a nil ctx", function()
        with_probes({ popen = function() return "main\n" end }, function()
            assert.equals("", env.volatile_facts(nil))
            assert.equals("", env.volatile_line(nil))
        end)
    end)
end)

describe("context.environment render", function()
    it("is idempotent: repeated calls return identical text", function()
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "true\n" end
            return nil
        end, exists = function(p) return p:find("busted") ~= nil end }, function()
            local ctx = make_ctx({ config = { PROJECT_ROOT = "/abs/project" } })
            assert.equals(env.render(ctx), env.render(ctx))
        end)
    end)
    it("is STABLE ACROSS TURNS: render() must not depend on current_turn (KV-cache prefix)", function()
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "true\n" end
            return nil
        end, exists = function(p) return p:find("busted") ~= nil end }, function()
            local early = env.render(make_ctx({ current_turn = 1, config = { PROJECT_ROOT = "/abs/project" } }))
            local late  = env.render(make_ctx({ current_turn = 99, config = { PROJECT_ROOT = "/abs/project" } }))
            assert.equals(early, late,
                "system prompt must be byte-identical across turns; a per-turn value here destroys the KV-cache prefix")
        end)
    end)

    it("contains the ENVIRONMENT header and points at dynamic_context", function()
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "true\n" end
            return nil
        end }, function()
            local block = env.render(make_ctx({ config = { PROJECT_ROOT = "/abs/project" } }))
            assert.is_truthy(block:find("=== ENVIRONMENT ===", 1, true))
            assert.is_truthy(block:find("<dynamic_context>", 1, true), "must reference the volatile source")
        end)
    end)

    it("returns nil when no facts are available (section is simply omitted)", function()
        with_probes({ popen = function() error("boom") end, exists = function() return false end }, function()
            assert.is_nil(env.render(make_ctx()))
        end)
    end)

    it("never raises for hostile inputs", function()
        local hosts = { nil, {}, { config = nil }, { config = { PROJECT_ROOT = 123 } }, { config = { PROJECT_ROOT = "" } } }
        with_probes({ popen = function() error("boom") end, exists = function() error("boom") end }, function()
            for i, ctx in ipairs(hosts) do
                local ok = pcall(env.render, ctx)
                assert.is_true(ok, "render must not raise for input #" .. i)
            end
        end)
    end)

    it("writes nothing to the screen while degrading", function()
        local real_write = io.write
        local captured = {}
        io.write = function(...) table.insert(captured, tostring((...))) return true end
        local ok, err = pcall(function()
            with_probes({ popen = function() error("boom") end, exists = function() error("boom") end }, function()
                env.render(make_ctx())
                env.volatile_facts(make_ctx())
            end)
        end)
        io.write = real_write
        assert.is_true(ok, tostring(err))
        assert.equals(0, #captured, "module must stay silent on degradation")
    end)
end)

describe("context.environment config integration", function()
    it("exposes TEST_COMMAND and ENV_TTL_SECONDS defaults from config.lua", function()
        local cfg = require("config").get()
        assert.is_string(cfg.TEST_COMMAND)
        assert.equals(60, cfg.ENV_TTL_SECONDS)
    end)
end)
-- ============================================================================
-- INTEGRATION: builder.lua wiring (Step 2). Runs under busted so the test_shim
-- provides the socket/ui stubs that a bare `lua` process does not.
-- ============================================================================
describe("builder integration with environment facts", function()
    local builder = require("context.builder")
    --- ctx stub shaped for get_recency_block (see tools/__tests__/test_context_improvements.lua).
    local function make_full_ctx(config)
        return {
            config = config or { PROJECT_ROOT = "/abs/project" },
            flow_config = {
                storage = { include_pinned_in_recency = false },
                context_injection = { reasoning_echo = { enabled = false } },
                token_estimation = { chars_per_token = 3.5 },
            },
            knowledge_base = {}, file_states = {}, pinned_files = {}, turn_requested_files = {},
            promoted_files = {}, execution_plan = {}, last_actions = {}, search_history = {},
            recent_tool_outputs = {}, thoughts = {}, current_turn = 4,
        }
    end
    it("injects the ENVIRONMENT section between directives and the tool manifest", function()
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "true\n" end
            return nil
        end, exists = function(p) return p:find("run_tests.sh") ~= nil end }, function()
            local ctx = make_full_ctx({ PROJECT_ROOT = "/abs/project", TEST_COMMAND = "./run_tests.sh" })
            local prompt = builder.get_system_prompt(ctx, {
                prompt_file = "prompts/coder.md", allowed_tools = { "shell" },
            })
            assert.is_truthy(prompt:find("=== ENVIRONMENT ===", 1, true), "ENV section must be present")
            -- Order requirement: directives BEFORE env, env BEFORE the tool manifest.
            local d, e = prompt:find("=== ENGINE ===", 1, true)
            local env_at = prompt:find("=== ENVIRONMENT ===", 1, true)
            assert.is_truthy(d and e and env_at, "all three sections must exist")
            assert.is_true(d < env_at, "ENVIRONMENT must follow the ENGINE directives")
        end)
    end)
    it("omits the section entirely when no facts are available", function()
        with_probes({ popen = function() error("boom") end, exists = function() return false end }, function()
            local ctx = make_full_ctx()
            local prompt = builder.get_system_prompt(ctx, {
                prompt_file = "prompts/coder.md", allowed_tools = { "shell" },
            })
            assert.is_nil(prompt:find("=== ENVIRONMENT ===", 1, true), "no facts => no section")
            -- The prompt must still be assembled and non-empty.
            assert.is_truthy(#prompt > 0)
        end)
    end)
    it("emits the volatile line into the recency block, tagged with the turn", function()
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "true\n" end
            if cmd:find("abbrev%-ref") then return "main\n" end
            return "3\n"
        end }, function()
            local ctx = make_full_ctx({ PROJECT_ROOT = "/abs/project" })
            local recency = builder.get_recency_block(ctx, {}, "")
            assert.is_truthy(recency:find("<environment_volatile>", 1, true))
            assert.is_truthy(recency:find("git: branch=main, dirty=3 %(as of turn 4%)"))
        end)
    end)
    it("emits NO volatile block when git is unavailable", function()
        with_probes({ popen = function() return nil end, exists = function() return false end }, function()
            local ctx = make_full_ctx({ PROJECT_ROOT = "/abs/project" })
            local recency = builder.get_recency_block(ctx, {}, "")
            assert.is_nil(recency:find("<environment_volatile>", 1, true))
            assert.is_nil(recency:lower():find("not a git", 1, true))
        end)
    end)
    it("places the volatile block before pinned files so truncation keeps it", function()
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "true\n" end
            if cmd:find("abbrev%-ref") then return "main\n" end
            return "1\n"
        end }, function()
            local ctx = make_full_ctx({ PROJECT_ROOT = "/abs/project" })
            ctx.flow_config.storage.include_pinned_in_recency = true
            ctx.pinned_files["src/main.lua"] = true
            ctx.knowledge_base["src/main.lua"] = "local x = 1\n"
            local recency = builder.get_recency_block(ctx, {}, "")
            local env_at = recency:find("<environment_volatile>", 1, true)
            local file_at = recency:find('<file_context path="src/main.lua"', 1, true)
            assert.is_truthy(env_at and file_at)
            assert.is_true(env_at < file_at, "volatile facts must precede pinned file content")
        end)
    end)
    it("is idempotent across repeated prompt builds (no accumulation)", function()
        with_probes({ popen = function(cmd)
            if cmd:find("is%-inside%-work%-tree") then return "true\n" end
            return nil
        end }, function()
            local ctx = make_full_ctx({ PROJECT_ROOT = "/abs/project" })
            local cfg = { prompt_file = "prompts/coder.md", allowed_tools = { "shell" } }
            local first = builder.get_system_prompt(ctx, cfg)
            local second = builder.get_system_prompt(ctx, cfg)
            assert.equals(first, second, "repeated builds must be byte-identical")
            -- Exactly one ENVIRONMENT section, never two.
            local _, count = first:gsub("=== ENVIRONMENT ===", "")
            assert.equals(1, count)
        end)
    end)
end)