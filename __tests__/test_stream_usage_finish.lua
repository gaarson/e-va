-- Busted: usage-only final SSE chunk must not erase finish_reason; provider asks for usage.
local stream_mod = require("llm_handler.stream")
local providers = require("llm_providers")
local json = require("JSON")
-- Snapshot the ambient module state so this mock cannot leak into suites that
-- run after us: busted executes every file in ONE Lua state.
local orig_preload_patcher_core = package.preload["patcher_core"]
local orig_loaded_patcher_core = package.loaded["patcher_core"]
package.preload["patcher_core"] = function()
    return {
        setup_esc_monitor = function() end,
        teardown_esc_monitor = function() end,
        consume_esc = function() return false end,
        consume_sigint = function() return false end
    }
end
local function make_mock_stream(chunks)
    local idx = 0
    return {
        get_next_chunk = function(self, timeout)
            idx = idx + 1
            if idx > #chunks then
                return nil, "EOF"
            end
            return chunks[idx], nil
        end
    }
end
local function make_mock_provider()
    return {
        extract_stream = function(json_str)
            local ok, part = pcall(json.decode, json, json_str)
            if not ok or not part or not part.choices or not part.choices[1] then
                return nil, nil
            end
            local delta = part.choices[1].delta
            if not delta then return nil, nil end
            return delta.content, delta.reasoning_content
        end
    }
end
describe("MSV5 stream usage + finish_reason", function()
    before_each(function()
        package.loaded["patcher_core"] = nil
        package.preload["patcher_core"] = function()
            return {
                setup_esc_monitor = function() end,
                teardown_esc_monitor = function() end,
                consume_esc = function() return false end,
                consume_sigint = function() return false end
            }
        end
    end)
    after_each(function()
        package.preload["patcher_core"] = orig_preload_patcher_core
        package.loaded["patcher_core"] = orig_loaded_patcher_core
    end)
    it("provider requests include_usage only when streaming", function()
        local p = providers.get("openai")
        local on = p.build_payload({ model = "m", params = { stream = true } }, {}, {})
        assert.is_not_nil(on.stream_options)
        assert.is_true(on.stream_options.include_usage)
        local off = p.build_payload({ model = "m", params = { stream = false } }, {}, {})
        assert.is_nil(off.stream_options)
    end)
    it("finish_reason survives the trailing usage-only chunk", function()
        local c1 = "data: " .. json:encode({ choices = {{ delta = { content = "hi" } }} }) .. "\n\n"
        local c2 = "data: " .. json:encode({ choices = {{ delta = {}, finish_reason = "length" }} }) .. "\n\n"
        -- usage-only chunk: no choices field at all (or empty choices)
        local c3 = "data: " .. json:encode({ usage = { prompt_tokens = 100, completion_tokens = 5, prompt_tokens_details = { cached_tokens = 80 } } }) .. "\n\n"
        local c4 = "data: [DONE]\n\n"
        local stream = make_mock_stream({ c1, c2, c3, c4 })
        local profile = { params = { stream_timeout = 10 } }
        local provider = make_mock_provider()
        local r = stream_mod.process_stream(stream, profile, provider, nil)
        assert.equals("length", r.finish_reason)
        assert.is_not_nil(r.usage)
        assert.equals(100, r.usage.prompt_tokens)
        assert.equals(5, r.usage.completion_tokens)
        assert.equals(80, r.usage.prompt_tokens_details.cached_tokens)
    end)
    it("finish_reason from last_part still works when no sticky field set", function()
        -- Normal case: finish_reason in the last chunk with choices
        local c1 = "data: " .. json:encode({ choices = {{ delta = { content = "ok" } }} }) .. "\n\n"
        local c2 = "data: " .. json:encode({ choices = {{ delta = {}, finish_reason = "stop" }} }) .. "\n\n"
        local c3 = "data: [DONE]\n\n"
        local stream = make_mock_stream({ c1, c2, c3 })
        local profile = { params = { stream_timeout = 10 } }
        local provider = make_mock_provider()
        local r = stream_mod.process_stream(stream, profile, provider, nil)
        assert.equals("stop", r.finish_reason)
    end)
end)