-- protocol/markers.lua
-- Single source of truth for the protocol marker strings (AUDIT.md A1).
--
-- WHY THIS MODULE EXISTS
-- The markers below are a WIRE PROTOCOL between the engine, the tools and the LLM.
-- Each one used to be duplicated as a bare literal at every recognition site, so
-- editing the text in one place silently broke detection everywhere else: nothing
-- crashes, the signal is simply dropped and the agent loops or skips a stage. That
-- failure mode is invisible in logs, which is why the audit rates it critical.
--
-- WHAT IS DELIBERATELY *NOT* MIGRATED
-- Log-message literals (logger.info / logger.warn / logger.error) are intentionally
-- left as inline strings at their call sites. They do not participate in routing:
-- nobody branches on them, so centralising them would add coupling for zero benefit
-- and would churn every log line in the codebase. Likewise, user-facing EMITTED
-- message strings must stay byte-identical -- build them from MARKERS by
-- concatenation so the rendered text does not shift by a single character.
--
-- TWO DIFFERENT MATCHING SEMANTICS -- THEY ARE NOT INTERCHANGEABLE
--   M.find(text, key)      plain substring search anywhere in the text.
--                          Mirrors the sites that use text:find(lit, 1, true).
--   M.match_head(head, key) anchored prefix test.
--                          Mirrors the sites that use head:match('^%[' ...) patterns
--                          (context/messages.lua, context/builder.lua) and the
--                          head:sub(1, #p) == p comparisons in agent/ms_router.lua.
-- Collapsing one into the other would change which branch fires. Do not "simplify".
--
-- PREFIX COLLISION IS A REAL HAZARD
-- '[MCP ERROR]' is a substring relationship with '[MCP EXECUTION ERROR]' and
-- '[MCP IPC ERROR]'. tools/mcp_client.lua relies on testing the LONGEST first, and
-- multi_stage_executor/result_ingest.lua distinguishes error labels the same way.
-- M.KEY_ORDER therefore encodes most-specific-first ordering, and
-- agent/__tests__/test_protocol_markers.lua enforces that invariant programmatically.

local M = {}

-- ============================================================================
-- MARKERS
-- ============================================================================
-- Exact current literal strings. Changing a value here changes the protocol:
-- update the emitter and the recogniser together, or the signal is lost.
M.MARKERS = {
    -- Multi-stage lane
    MULTI_STAGE          = "[MULTI-STAGE",

    -- MCP subsystem. MCP is the shortest prefix of the two error markers below,
    -- so it MUST come after them in KEY_ORDER.
    MCP                  = "[MCP",
    MCP_OUTPUT           = "[MCP OUTPUT",
    MCP_EXECUTION_ERROR  = "[MCP EXECUTION ERROR]",
    MCP_IPC_ERROR        = "[MCP IPC ERROR]",
    MCP_ERROR            = "[MCP ERROR]",

    -- Generic result / failure vocabulary
    RESULT               = "[RESULT]",
    ERROR                = "[ERROR]",
    SECURITY_DENY        = "[SECURITY DENY]",
    PATCH_FAILED         = "[PATCH FAILED]",
    DISK_ERROR           = "[DISK ERROR]",
    SUCCESS              = "[SUCCESS]",
    FATAL                = "[FATAL]",

    -- Dynamic-context wrapper injected by context/builder.lua
    DYNAMIC_CONTEXT      = "<dynamic_context>",

    -- Tool-output families recognised by the head-truncation guard
    TOOL_DOCS            = "[TOOL_DOCS",
    SHELL                = "[SHELL",
    SEARCH               = "[SEARCH",
    FILE                 = "[FILE",
    TOOL                 = "[TOOL",
}

-- ============================================================================
-- KEY_ORDER
-- ============================================================================
-- Ordered array of marker KEYS, MOST SPECIFIC FIRST.
--
-- This order is load-bearing for M.detect(): the first match wins, so a short
-- marker listed before a longer marker that CONTAINS it would shadow the longer
-- one and return the wrong kind. Concretely:
--   '[MCP EXECUTION ERROR]' contains '[MCP'  -> MCP_EXECUTION_ERROR must precede MCP
--   '[MCP IPC ERROR]'       contains '[MCP'  -> MCP_IPC_ERROR must precede MCP
--   '[MCP ERROR]'           contains '[MCP'  -> MCP_ERROR must precede MCP
--   '[MCP EXECUTION ERROR]' contains '[MCP ERROR]'? No -- but '[MCP ERROR]' is still
--     more specific than '[MCP', so it is ranked above it.
--
-- The invariant is asserted by the unit test, not merely documented here.
M.KEY_ORDER = {
    "MCP_EXECUTION_ERROR",
    "MCP_IPC_ERROR",
    "MCP_ERROR",
    "MCP_OUTPUT",
    "SECURITY_DENY",
    "PATCH_FAILED",
    "DISK_ERROR",
    "MULTI_STAGE",
    "DYNAMIC_CONTEXT",
    "TOOL_DOCS",
    "SUCCESS",
    "RESULT",
    "ERROR",
    "FATAL",
    "SHELL",
    "SEARCH",
    "FILE",
    "TOOL",
    "MCP",
}

-- ============================================================================
-- INTERNAL: pattern escaping
-- ============================================================================
-- M.match_head() builds a Lua pattern from a marker. Marker text contains Lua
-- magic characters ('-', '[', ']', '(', ')', '.', '+', '*', '?', '^', '$', '%'),
-- so they must be escaped or the pattern would behave like a wildcard/quantifier
-- and match things it was never meant to match.
local function escape_pattern(s)
    return (s:gsub("[%^%$%(%)%%%.%*%+%-%?%[%]]", "%%%0"))
end

-- Cache escaped forms: markers are immutable and matched far more often than
-- they are defined, so escaping once per key is worth it.
local escaped_cache = {}
local function escaped(key)
    local e = escaped_cache[key]
    if not e then
        local lit = M.MARKERS[key]
        if not lit then return nil end
        e = escape_pattern(lit)
        escaped_cache[key] = e
    end
    return e
end

-- ============================================================================
-- PUBLIC API
-- ============================================================================
--- Plain substring search for a marker anywhere in the text.
-- Equivalent to the historical `text:find(LITERAL, 1, true)` call sites.
-- Nil-safe: any non-string input (nil, number, table, boolean) yields false
-- rather than raising, because these predicates run on arbitrary tool output.
-- @param text any value
-- @param key  string, a key of M.MARKERS
-- @return boolean
function M.find(text, key)
    local lit = M.MARKERS[key]
    if not lit then return false end
    if type(text) ~= "string" then return false end
    return text:find(lit, 1, true) ~= nil
end

--- Anchored prefix test: does `head` START with the marker?
-- Equivalent to the historical `head:match("^%[SHELL")` style guards.
-- Magic characters in the marker are escaped, so the comparison stays literal.
-- Nil-safe like M.find.
-- @param head string, typically the first N characters of a message
-- @param key  string, a key of M.MARKERS
-- @return boolean
function M.match_head(head, key)
    local pat = escaped(key)
    if not pat then return false end
    if type(head) ~= "string" then return false end
    return head:match("^" .. pat) ~= nil
end

--- General-purpose recognizer: return the KEY of the most specific marker
-- present in `text`, or nil when no marker is present.
-- Scans M.KEY_ORDER, so most-specific-first ordering decides which key wins when
-- several markers occur in the same string.
-- @param text any value
-- @return string|nil  a key of M.MARKERS, or nil
function M.detect(text)
    if type(text) ~= "string" then return nil end
    for _, key in ipairs(M.KEY_ORDER) do
        if M.find(text, key) then return key end
    end
    return nil
end

-- ============================================================================
-- NOISE_PREFIXES
-- ============================================================================
-- Tool outputs and engine injections are stored as role="user" but are NOT the
-- task. agent/ms_router.lua consumes this list instead of owning a private copy,
-- so the two definitions cannot drift.
--
-- NOTE: this list is compared with `head:sub(1, #p) == p` (a literal prefix
-- compare), NOT with M.match_head(). The semantics happen to agree for these
-- strings, but the router's comparison is preserved verbatim on purpose -- this
-- refactor must not change runtime behaviour.
--
-- Entries here are intentionally a SUPERSET of M.MARKERS: some prefixes
-- ('[SYSTEM', '[OUTPUT]', '[HANDOFF', ...) are noise-filter concerns only and are
-- not protocol markers routed anywhere.
M.NOISE_PREFIXES = {
    "[SYSTEM", "[TOOL_DOCS", "[OUTPUT]", "[SHELL", "[SEARCH", "[FILE", "[TOOL",
    "[MCP", "[MULTI-STAGE", "[RESULT]", "[ERROR]", "[SECURITY", "<dynamic_context>",
    "[HANDOFF", "[CONTEXT SUMMARY", "[SUMMARY",
    -- [MSV3:noise-prefixes] engine/tool outputs that must never become task context
    "[SUCCESS", "[PATCH FAILED", "[DISK ERROR", "[FATAL", "[USER REPLY",
    "[VISUAL", "[NEXT ACTION", "[WORKER", "<worker_context", "<observation",
    "[MCP OUTPUT", "[END_",
}

return M