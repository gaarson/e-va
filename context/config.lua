-- context/config.lua
-- Configuration constants, defaults, and model profile merging.
local M = {}
local utils = require("utils")
-- ========================================================================
-- [CFG-PRECEDENCE] THIS TABLE IS THE deep_merge BASE — MOST KEYS HERE ARE DEAD
--
-- context/context_flow.lua builds the effective config as:
--     self.flow_config = utils.deep_merge(M.DEFAULT_CONFIG, flow_config or {})
-- M.DEFAULT_CONFIG (below) is the BASE and flow_config is cfg.CONTEXT_FLOW from
-- config.lua. Therefore config.lua WINS on every overlapping key: for any key
-- also present in cfg.CONTEXT_FLOW, editing the value HERE has NO effect at
-- runtime. Keys unique to this table (e.g. context_injection.tool_docs,
-- IMPORTANCE_SCORES, the chat/reasoning profiles) are still live.
--
-- See config.lua for the authoritative, annotated list of the currently
-- divergent keys (storage.*, context_injection.mode/max_recency_tokens/
-- max_search_digest_tokens, model_profiles.coding.*).
-- ========================================================================
M.DEFAULT_CONFIG = {
    storage = {
        max_history_messages = 200,
        max_history_tokens = 160000,
        include_pinned_in_recency = true,
    },
    context_injection = {
        mode = "stable_append",
        recency_block_enabled = true,
        search_digest_enabled = true,
        max_recency_tokens = 4000,
        max_search_digest_tokens = 2000,
        -- [MSV5:reasoning-echo] show the agent its own last reasoning (appended at prompt END => KV-safe)
        reasoning_echo = { enabled = true, max_thoughts = 1, max_chars = 1500, max_turn_age = 3 },
        -- [DOCS-LEDGER] Deferred tool documentation delivery. Docs are enqueued on a tool's first
        -- real invocation and injected as the FIRST part of the recency block, so they survive the
        -- truncation-from-end budget pass instead of being sliced out of a tool payload.
        tool_docs = {
            enabled = true,           -- false => never inject deferred docs (bare calls still work)
            max_docs_per_turn = 4,    -- cap docs injected per context build (rest wait for next turn)
            max_doc_chars = 6000,     -- per-doc size ceiling before utf8_safe_truncate kicks in
            max_pending = 8,          -- queue ceiling; oldest entries are dropped past this
        },
    },
    command_flow = {
      max_retries = 3,
      tool_syntax_guard = true,
      max_syntax_retries = 3,
      syntax_reinject_manifest = false,      -- true = full manifest even on 1st attempt
      syntax_guard_ignore_code_fences = true,-- ignore ```lua/```text examples in prose
      auto_squash_on_mutation = true,
      continuation_prompt = "ok",
      dedup_exceptions = { "task_complete*", "delegate_plan*", "shell*", "mcp_browser_*", "search*", "read_file*", "read_chunk*" },
    },
    token_estimation = {
        chars_per_token = 3.5,
        system_prompt_estimate = 6000,
        reserved_output = 5000,
    },

    model_profiles = {
        reasoning = {
            context_injection = { mode = "separate_message" },
            command_flow = { max_retries = 5 },
        },
        coding = {
            context_injection = { mode = "stable_append", max_recency_tokens = 6000 },
            command_flow = { auto_squash_on_mutation = true },
            storage = { max_history_tokens = 120000 }
        },
        chat = {
            context_injection = { recency_block_enabled = false, search_digest_enabled = false },
            command_flow = { max_retries = 2 },
            storage = { max_history_messages = 50, max_history_tokens = 40000 }
        }
    }
}
M.IMPORTANCE_SCORES = {
    TASK_DESCRIPTION = 100,
    USER_QUESTION = 80,
    ASSISTANT_REASONING = 40,
    TOOL_OUTPUT = 20,
    SQUASHED_MUTATION = 5,
}
function M.apply_model_profile(flow_config, profile_name)
    if not profile_name or not flow_config.model_profiles[profile_name] then
        return flow_config
    end
    return utils.deep_merge(flow_config, flow_config.model_profiles[profile_name])
end
return M
