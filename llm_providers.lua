local M = {}
local utils = require("utils")

M.registry = {}

function M.register(name, interface)
    M.registry[name] = interface
end

function M.get(name)
    return M.registry[name] or M.registry["openai"] -- Fallback
end

M.register("openai", {
    build_payload = function(profile, messages, options)
        local override_params = options and options.override_params or {}
        local payload = {
            model = profile.model,
            messages = messages,
        }
        if profile.params then
            payload = utils.deep_merge(payload, profile.params)
        end
        -- [MSV5:param-policy] optional drop-list: lets an operator strip backend-specific keys
        -- (thinking_token_budget, reasoning_effort, chat_template_kwargs, ...) that a strict
        -- OpenAI-compatible server would reject with HTTP 400. Absent policy => no-op, so the
        -- default payload is byte-identical to before. Runs BEFORE override_params so an explicit
        -- per-call override can still force a key back in.
        local policy = profile.params and profile.params.param_policy
        if policy and type(policy.drop_params) == "table" then
            for _, k in ipairs(policy.drop_params) do
                payload[k] = nil
            end
        end
        if override_params then
            payload = utils.deep_merge(payload, override_params)
        end
        if payload.stream == nil then payload.stream = false end
        -- [MSV5:stream-usage] ask for usage in the final SSE chunk (OpenAI-compatible servers)
        if payload.stream then
            payload.stream_options = utils.deep_merge(payload.stream_options or {}, { include_usage = true })
        end
        for k, v in pairs(payload) do
            if v == nil then
                payload[k] = nil
            end
        end

        return payload
    end,

    extract_sync = function(data)
        if type(data) ~= "table" or not data.choices or not data.choices[1] then return nil end
        local msg = data.choices[1].message
        if not msg then return nil end

        local content = msg.content or ""
        return content
    end,

    extract_stream = function(json_str)
        local json = require("JSON")
        local ok, part = pcall(json.decode, json, json_str)
        if not ok or not part or not part.choices or not part.choices[1] then return nil, nil end
        local delta = part.choices[1].delta
        if not delta then return nil, nil end
        local reasoning = delta.reasoning_content or delta.reasoning
        if reasoning == nil then reasoning = nil
        elseif reasoning == "" then reasoning = ""
        end
        return delta.content, reasoning
    end
})

M.register("anthropic", {
    build_payload = function(profile, messages, options)

        local system_msg = ""
        local filtered_msgs = {}
        for _, m in ipairs(messages) do
            if m.role == "system" then system_msg = system_msg .. m.content .. "\n"
            else table.insert(filtered_msgs, m) end
        end

        local payload = {
            model = profile.model,
            system = system_msg ~= "" and utils.trim(system_msg) or nil,
            messages = filtered_msgs,
            max_tokens = profile.params.max_tokens or 4096
        }
        if profile.params.stream ~= nil then payload.stream = profile.params.stream end
        return payload
    end,

    extract_sync = function(data)
        if type(data) ~= "table" or not data.content or not data.content[1] then return nil end
        return data.content[1].text or ""
    end,

    extract_stream = function(json_str)
        local json = require("JSON")
        local ok, part = pcall(json.decode, json, json_str)
        if not ok or not part then return nil, nil end

        if part.type == "content_block_delta" and part.delta and part.delta.text then
            return part.delta.text, nil
        end
        return nil, nil
    end
})

return M