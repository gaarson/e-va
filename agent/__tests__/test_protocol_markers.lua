-- agent/__tests__/test_protocol_markers.lua
-- Locks the protocol marker module (AUDIT.md A1).
--
-- protocol/markers.lua is dependency-free, so no package.loaded mocks are needed here.
-- These tests exist because the markers are a WIRE PROTOCOL: a typo or a reordered
-- KEY_ORDER does not crash anything, it silently drops a routing signal. The assertions
-- below are the only thing standing between such an edit and an invisible regression.

local markers = require("protocol.markers")

describe("protocol.markers", function()

    -- ------------------------------------------------------------------
    -- (1) Constants
    -- ------------------------------------------------------------------
    describe("MARKERS constants", function()
        local EXPECTED = {
            MULTI_STAGE         = "[MULTI-STAGE",
            MCP                 = "[MCP",
            MCP_OUTPUT          = "[MCP OUTPUT",
            MCP_EXECUTION_ERROR = "[MCP EXECUTION ERROR]",
            MCP_IPC_ERROR       = "[MCP IPC ERROR]",
            RESULT              = "[RESULT]",
            ERROR               = "[ERROR]",
            SECURITY_DENY       = "[SECURITY DENY]",
            PATCH_FAILED        = "[PATCH FAILED]",
            DISK_ERROR          = "[DISK ERROR]",
            SUCCESS             = "[SUCCESS]",
            DYNAMIC_CONTEXT     = "<dynamic_context>",
            TOOL_DOCS           = "[TOOL_DOCS",
            SHELL               = "[SHELL",
            SEARCH              = "[SEARCH",
            FILE                = "[FILE",
            TOOL                = "[TOOL",
            FATAL               = "[FATAL]",
        }

        it("holds a non-empty string for every constant", function()
            local count = 0
            for key, value in pairs(markers.MARKERS) do
                assert.is_string(value)
                assert.is_true(#value > 0, key .. " is empty")
                count = count + 1
            end
            assert.is_true(count > 0, "MARKERS table is empty")
        end)

        it("matches the exact wire literals", function()
            for key, literal in pairs(EXPECTED) do
                assert.are.equal(literal, markers.MARKERS[key])
            end
        end)

        it("declares every KEY_ORDER entry in MARKERS", function()
            for _, key in ipairs(markers.KEY_ORDER) do
                assert.is_string(markers.MARKERS[key], "KEY_ORDER references unknown key: " .. tostring(key))
            end
        end)
    end)

    -- ------------------------------------------------------------------
    -- (2) find() semantics and nil-safety
    -- ------------------------------------------------------------------
    describe("find()", function()
        it("returns a boolean for a plain substring hit", function()
            assert.is_true(markers.find("boom [MCP ERROR] here", "MCP_ERROR"))
            assert.is_false(markers.find("nothing to see", "MCP_ERROR"))
        end)

        it("is nil-safe for nil, numbers and tables", function()
            assert.is_false(markers.find(nil, "MCP"))
            assert.is_false(markers.find(42, "MCP"))
            assert.is_false(markers.find({}, "MCP"))
            assert.is_false(markers.find(true, "MCP"))
        end)

        it("returns false for an unknown key instead of raising", function()
            assert.is_false(markers.find("[MCP ERROR]", "NOT_A_MARKER"))
        end)

        it("does not treat the marker as a Lua pattern", function()
            -- '[MULTI-STAGE' contains '-' and '['; as a pattern these would be a quantifier
            -- and a set opener. As a literal they must match nothing extra.
            assert.is_false(markers.find("[MULTIXSTAGE", "MULTI_STAGE"))
            assert.is_true(markers.find("[MULTI-STAGE RESULT]", "MULTI_STAGE"))
        end)
    end)

    -- ------------------------------------------------------------------
    -- (3) KEY_ORDER: most specific first
    -- ------------------------------------------------------------------
    describe("KEY_ORDER", function()
        it("places every longer marker before any marker that contains it", function()
            -- This is the invariant protecting tools/mcp_client.lua and
            -- multi_stage_executor/result_ingest.lua: if '[MCP' were ranked above
            -- '[MCP EXECUTION ERROR]', detect() would report the wrong error kind.
            for i, a in ipairs(markers.KEY_ORDER) do
                for j, b in ipairs(markers.KEY_ORDER) do
                    if i < j then
                        local la = markers.MARKERS[a]
                        local lb = markers.MARKERS[b]
                        local shadowed = (lb:find(la, 1, true) ~= nil) and (la ~= lb)
                        assert.is_false(shadowed,
                            string.format("'%s' (%s) precedes '%s' (%s) which contains it",
                                a, la, b, lb))
                    end
                end
            end
        end)

        it("lists the MCP error markers before the bare MCP marker", function()
            local rank = {}
            for idx, key in ipairs(markers.KEY_ORDER) do rank[key] = idx end
            assert.is_true(rank.MCP_EXECUTION_ERROR < rank.MCP)
            assert.is_true(rank.MCP_IPC_ERROR < rank.MCP)
            assert.is_true(rank.MCP_ERROR < rank.MCP)
        end)
    end)

    -- ------------------------------------------------------------------
    -- (4) match_head() anchoring
    -- ------------------------------------------------------------------
    describe("match_head()", function()
        it("is true when the marker starts the string", function()
            assert.is_true(markers.match_head("[MCP ERROR] x", "MCP"))
        end)

        it("is false when the marker appears mid-string", function()
            assert.is_false(markers.match_head("prefix [MCP ERROR]", "MCP"))
        end)

        it("is nil-safe", function()
            assert.is_false(markers.match_head(nil, "MCP"))
            assert.is_false(markers.match_head(7, "MCP"))
            assert.is_false(markers.match_head("[MCP ERROR]", "NOT_A_MARKER"))
        end)
    end)

    -- ------------------------------------------------------------------
    -- (5) match_head() escapes pattern magic characters
    -- ------------------------------------------------------------------
    describe("match_head() magic characters", function()
        it("treats '-' and '[' literally rather than as pattern syntax", function()
            assert.is_false(markers.match_head("[MULTIXSTAGE", "MULTI_STAGE"))
            assert.is_true(markers.match_head("[MULTI-STAGE RESULT]", "MULTI_STAGE"))
        end)

        it("matches every marker against its own literal", function()
            for key, literal in pairs(markers.MARKERS) do
                assert.is_true(markers.match_head(literal, key),
                    "match_head failed on its own literal for " .. key)
            end
        end)

        it("does not let a bracket marker match an unrelated bracket", function()
            assert.is_false(markers.match_head("[SHELX", "SHELL"))
            assert.is_false(markers.match_head("<dynamic_contex>", "DYNAMIC_CONTEXT"))
        end)
    end)

    -- ------------------------------------------------------------------
    -- (6) detect()
    -- ------------------------------------------------------------------
    describe("detect()", function()
        it("returns the most specific key when several markers occur", function()
            assert.are.equal("MCP_EXECUTION_ERROR",
                markers.detect("failed: [MCP EXECUTION ERROR] while calling [MCP]"))
            assert.are.equal("MCP_IPC_ERROR", markers.detect("[MCP IPC ERROR]: pipe closed"))
            assert.are.equal("MCP_ERROR", markers.detect("[MCP ERROR] bad json"))
        end)

        it("returns nil for plain prose", function()
            assert.is_nil(markers.detect("just some ordinary prose"))
            assert.is_nil(markers.detect(""))
        end)

        it("is nil-safe", function()
            assert.is_nil(markers.detect(nil))
            assert.is_nil(markers.detect({}))
        end)
    end)

    -- ------------------------------------------------------------------
    -- (7) NOISE_PREFIXES
    -- ------------------------------------------------------------------
    describe("NOISE_PREFIXES", function()
        it("is a non-empty array of strings", function()
            assert.is_table(markers.NOISE_PREFIXES)
            local count = 0
            for _, prefix in ipairs(markers.NOISE_PREFIXES) do
                assert.is_string(prefix)
                assert.is_true(#prefix > 0)
                count = count + 1
            end
            assert.is_true(count > 0, "NOISE_PREFIXES is empty")
        end)

        it("still contains the multi-stage and dynamic-context prefixes", function()
            local seen = {}
            for _, prefix in ipairs(markers.NOISE_PREFIXES) do seen[prefix] = true end
            assert.is_true(seen["[MULTI-STAGE"])
            assert.is_true(seen["<dynamic_context>"])
        end)
    end)
end)
