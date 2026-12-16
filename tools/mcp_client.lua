local M = {}
-- ИСПОЛЬЗУЕМ CJSON ДЛЯ БЕЗОПАСНОСТИ ПАМЯТИ
local json = require("cjson.safe")
local ipc = require("ipc_mcp") 
local utils = require("utils")
local logger = require("logger")
local encoding = require("utils.encoding")
local strings = require("utils.strings")
local markers = require("protocol.markers") -- [AUDIT A1]

local msg_id = 0

local function rpc_call(proc, method, params)
    msg_id = msg_id + 1
    local req = {
        jsonrpc = "2.0",
        id = msg_id,
        method = method,
        params = params or {}
    }

    ipc.mcp_write(proc, json.encode(req))

    while true do
        -- logger.info(string.format("[LUA-DEBUG] Waiting for IPC read on method '%s'...", method))
        local raw_res = ipc.mcp_read(proc, M.read_timeout or 30)
        -- logger.info(string.format("[LUA-DEBUG] IPC read returned type: %s", type(raw_res)), raw_res)

        if not raw_res then return nil, "Pipe closed or server crashed" end

        -- logger.info(string.format("[LUA-DEBUG] Processing string of length: %d bytes", #raw_res))

        local first_char = ""
        local snippet_limit = math.min(100, #raw_res)
        for i = 1, snippet_limit do
            local c = raw_res:sub(i, i)
            if c ~= " " and c ~= "\n" and c ~= "\r" and c ~= "\t" then
                first_char = c
                break
            end
        end

        -- logger.info("[LUA-DEBUG] First valid char identified as: '" .. tostring(first_char) .. "'")

        if first_char == "{" then
            -- logger.info("[LUA-DEBUG] Attempting cjson.decode...")
            local res, err = json.decode(raw_res)
            -- logger.info("[LUA-DEBUG] cjson.decode finished. Success: " .. tostring(res ~= nil))

            if res and type(res) == "table" then
                if res.id == msg_id then
                    return res, nil
                elseif res.method then
                    logger.info("[MCP Async Event]: " .. tostring(res.method))
                end
            else
                logger.warn("[MCP JSON PARSE ERROR]: " .. tostring(err) .. " (Length: " .. #raw_res .. ")")
            end
        elseif first_char ~= "" then
            local snippet = raw_res:sub(1, 100):gsub("\n", " ")
            logger.warn("[MCP STDOUT POLLUTION]: " .. snippet)
        end
    end
end

function M.init_server(name, command)
    logger.info("Initializing MCP Server: " .. name)
    local proc = ipc.spawn_mcp(command)
    if not proc then error("Failed to spawn MCP server") end

    local init_res, err = rpc_call(proc, "initialize", {
        protocolVersion = "2024-11-05",
        capabilities = {},
        clientInfo = { name = "e-va-agent", version = "1.0.0" }
    })

    if not init_res then error("Failed handshake: " .. tostring(err)) end

    local notif = { jsonrpc = "2.0", method = "notifications/initialized" }
    ipc.mcp_write(proc, json.encode(notif))

    return proc
end

function M.discover_tools(proc)
    local res, err = rpc_call(proc, "tools/list", {})
    if not res or not res.result or not res.result.tools then
        logger.error("Failed to load schema: " .. tostring(err))
        return {}
    end
    return res.result.tools
end

function M.execute_tool(proc, tool_name, json_args_string, ctx, server_name)
    local args_table = {}
    if json_args_string and utils.trim(json_args_string) ~= "" then
        local decoded, err = json.decode(json_args_string)
        if decoded and type(decoded) == "table" then 
            args_table = decoded 
        else
            return { output = "[MCP ERROR] Invalid JSON arguments provided.", signal = nil }
        end
    end

    M.read_timeout = (ctx and ctx.config and ctx.config.LIMITS and ctx.config.LIMITS.MCP_READ_TIMEOUT) or 30
    local res, err = rpc_call(proc, "tools/call", {
        name = tool_name,
        arguments = args_table
    })

    if not res then return { output = "[MCP IPC ERROR]: " .. tostring(err), signal = nil } end
    if res.error then return { output = "[MCP EXECUTION ERROR]: " .. json.encode(res.error), signal = "FAILURE" } end
    -- [MSV2:mcp-isError] MCP protocol-level tool error -> FAILURE signal
    if res.result and res.result.isError == true then
        local err_text = ""
        for _, cb in ipairs(res.result.content or {}) do
            if cb.type == "text" then err_text = err_text .. (cb.text or "") .. "\n" end
        end
        return { output = "[MCP EXECUTION ERROR]: " .. err_text, signal = "FAILURE" }
    end
    local output = ""
    local images_found = {}
    for _, content_block in ipairs(res.result.content or {}) do
        if content_block.type == "text" then
            output = output .. content_block.text .. "\n"
        elseif content_block.type == "image" then
            -- MCP image block: { type: "image", data: "<base64>", mimeType: "image/png" }
            -- or nested: { type: "image", source: { data: "<base64>", mimeType: "image/png" } }
            local img_data = nil
            local img_mime = "image/png"
            
            if content_block.source and content_block.source.data then
                img_data = content_block.source.data
                img_mime = content_block.source.mimeType or "image/png"
            elseif content_block.data then
                img_data = content_block.data
                img_mime = content_block.mimeType or "image/png"
            end
            
            if img_data then
                -- Handle data URI format: data:image/png;base64,<data>
                if img_data:match("^data:[^;]+;base64,") then
                    img_data = img_data:match("^data:[^;]+;base64,(.+)$")
                end
                if img_data and #img_data > 0 then
                    table.insert(images_found, { base64_data = img_data, mime_type = img_mime })
                end
            end
        end
    end

    -- [MSV2:mcp-images] Write images to PICTURES_DIR for the load_images() pipeline
    if #images_found > 0 then
        local pictures_dir = nil
        if ctx and ctx.config and ctx.config.PROJECT_ROOT and ctx.config.PICTURES_DIR then
            pictures_dir = ctx.config.PROJECT_ROOT .. '/' .. ctx.config.PICTURES_DIR
        end
        if pictures_dir then
            os.execute('mkdir -p ' .. strings.shell_quote(pictures_dir))
            -- Prefix: use server name if available, otherwise generic "mcp"
            local prefix = server_name and (server_name .. '_mcp') or 'mcp'
            -- Delete stale files for this server to prevent accumulation
            local exts = {"png", "jpg", "jpeg", "gif", "webp", "bmp"}
            for _, ext in ipairs(exts) do
                os.execute('find ' .. strings.shell_quote(pictures_dir) .. ' -maxdepth 1 -type f -name "' .. prefix .. '*.' .. ext .. '" -delete')
            end
            -- Determine extension from MIME type
            local mime_ext_map = {
                ["image/png"] = "png",
                ["image/jpeg"] = "jpg",
                ["image/gif"] = "gif",
                ["image/webp"] = "webp",
                ["image/bmp"] = "bmp",
            }
            local n_written = 0
            for i, img in ipairs(images_found) do
                local ext = mime_ext_map[img.mime_type] or "png"
                local filename
                if #images_found == 1 then
                    filename = prefix .. '.' .. ext
                else
                    filename = prefix .. '_' .. tostring(i) .. '.' .. ext
                end
                local full_path = pictures_dir .. '/' .. filename
                local raw = encoding.base64_decode(img.base64_data)
                local f = io.open(full_path, 'wb')
                if f then
                    f:write(raw)
                    f:close()
                    n_written = n_written + 1
                else
                    logger.warn('[MCP IMAGE] Failed to write: ' .. full_path)
                end
            end
            images_found = nil
            logger.info('[MCP IMAGE] Wrote ' .. n_written .. ' image(s) to ' .. pictures_dir)
        end
    end
    return { output = output, signal = nil, images = images_found }
end
-- [MSV2:mcp-manifest] derive episode policy from MCP schema + annotations
function M.build_manifest(tool_schema, overrides)
    local schema = tool_schema.inputSchema or {}
    local ann = tool_schema.annotations or {}
    local read_only = ann.readOnlyHint == true
    local destructive = ann.destructiveHint == true
    local idempotent = ann.idempotentHint == true
    local ov = overrides or {} -- [MSV4:mcp-policy] config overrides for annotation-less servers
    if ov.read_only ~= nil then read_only = ov.read_only end
    if ov.hitl_on_mutate ~= nil then destructive = ov.hitl_on_mutate end
    local required = schema.required or {}
    local properties = schema.properties or {}
    return {
        is_mutation = not read_only,
        validate_payload = function(payload)
            local json = require("cjson.safe")
            if not payload or payload:match("^%s*$") then
                if #required > 0 then return false, "MCP tool requires arguments: " .. table.concat(required, ", ") end
                return true, nil
            end
            local decoded, err = json.decode(payload)
            if not decoded or type(decoded) ~= "table" then
                return false, "MCP payload must be a valid JSON object. " .. tostring(err or "")
            end
            for _, key in ipairs(required) do
                if decoded[key] == nil then
                    return false, "Missing required MCP argument: " .. key
                end
            end
            for k, v in pairs(decoded) do
                local prop = properties[k]
                if prop and prop.type then
                    local t = type(v)
                    local ok = (prop.type == "string" and t == "string")
                        or (prop.type == "number" and t == "number")
                        or (prop.type == "integer" and t == "number")
                        or (prop.type == "boolean" and t == "boolean")
                        or (prop.type == "object" and t == "table")
                        or (prop.type == "array" and t == "table")
                    if not ok then
                        return false, string.format("MCP argument '%s' must be %s (got %s)", k, prop.type, t)
                    end
                end
            end
            return true, nil
        end,
        classify = function(result)
            local output = type(result) == "table" and tostring(result.output or "") or tostring(result or "")
            local signal = type(result) == "table" and tostring(result.signal or "") or ""
            if signal == "FAILURE" or signal == "ERROR" then return false, "signal=" .. signal end
            -- [AUDIT A1] Recognition moved onto markers.find(). ORDER IS LOAD-BEARING and is
            -- preserved: the longest/most specific marker is tested first, so '[MCP EXECUTION
            -- ERROR]' and '[MCP IPC ERROR]' win over the shorter '[MCP ERROR]' and the caller
            -- receives the precise error label. Reversing these lines would change behaviour.
            if markers.find(output, "MCP_EXECUTION_ERROR") then return false, "MCP execution error" end
            if markers.find(output, "MCP_IPC_ERROR") then return false, "MCP IPC error" end
            if markers.find(output, "MCP_ERROR") then return false, "MCP error" end
            return true, nil
        end,
        generate_hint = "PAYLOAD FORMAT: valid JSON object conforming to schema:\n" .. (require("cjson.safe").encode(schema) or "{}"),
        review_checks = "Verify the MCP tool result satisfies the goal. Check for error markers.",
        intent_guideline = "- `" .. (tool_schema.name or "?") .. "`: " .. (tool_schema.description or ""),
        ms = {
            target = "none",
            dedup = ov.dedup or ((read_only or idempotent) and "none" or "exact"),
            read_only = read_only,
            mutation_domain = read_only and "none" or "external", -- [MSV5:mutation-domain]
            policy = {
                max_steps = ov.max_steps or (read_only and 4 or 1),
                hitl_on_mutate = destructive,
                retry_on_fail = (ov.retry_on_fail ~= false),
            },
            success_criteria = "The MCP tool returns a non-error result that satisfies the stated goal.",
        },
    }
end
return M