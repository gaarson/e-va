-- ============================================================================
-- EXAMPLE STREAM HANDLER  (TTS-shaped)
-- ============================================================================
-- This file is an EXAMPLE ONLY. It is deliberately NOT named
-- "stream_handler.lua", so the agent never loads it automatically.
--
-- TO ENABLE:
--   1. Copy this file to .e-va-conf/stream_handler.lua
--          cp .e-va-conf/stream_handler.example.lua .e-va-conf/stream_handler.lua
--   2. Optionally point elsewhere / disable in .e-va-conf/config.lua:
--          return {
--              STREAM_HANDLER = {
--                  enabled = true,                              -- false = off
--                  path    = ".e-va-conf/stream_handler.lua",   -- or "/abs/path.lua"
--              },
--          }
--      (STREAM_HANDLER is deep-merged over the base config, so a per-project
--       override here is enough; no other file needs editing.)
--
-- WHAT YOU GET:
--   on_start()            first text token of a response arrived
--   on_chunk(text)        assistant TEXT only, reasoning already stripped
--   on_finish()           stream ended (or printer flushed) - flush your queue
--   on_tool_call(call,ctx) RESERVED / inert today, not wired into execution
--
-- HARD RULES FOR HOOK AUTHORS:
--   * Hooks run SYNCHRONOUSLY on the streaming path. NEVER sleep inside one:
--     hand work to another process/thread/coroutine and return immediately.
--     TTS always lags behind generation, so you MUST queue internally.
--
-- [BACKPRESSURE] THE ONE SANCTIONED WAY TO MAKE THE AGENT WAIT:
--   * on_chunk(text, agent_name) MAY return false (or { block = true }) meaning
--     "I am saturated - stop feeding me". Any other return keeps the old
--     fire-and-forget behaviour exactly.
--   * While parked the core polls on_drain(agent_name) -> boolean every
--     STREAM_HANDLER.poll_interval seconds and resumes as soon as it is truthy.
--   * Total parked time is capped by STREAM_HANDLER.max_wait_seconds (default
--     30); afterwards ONE warning is logged and the tap stays non-blocking, so a
--     stuck handler can never deadlock the pipeline.
--   * flush() performs one FINAL bounded drain wait BEFORE on_finish - that is
--     exactly how you make the next pipeline step wait for the last sentence to
--     finish being spoken.
--   * Parking holds back ONLY this tap. The terminal UI keeps printing and never
--     freezes. With neither hook defined the whole path is inert (zero sleeps).
--   * Chunks are small fragments ("Hello", " world", "!"), not sentences.
--     Accumulate until a sentence boundary before speaking.
--   * Errors inside hooks are caught and logged by the core; they will not crash
--     the agent, but they also will not be retried.
-- ============================================================================

local M = {}

-- Sentence terminators used to decide when a fragment is speakable.
local SENTENCE_END = "[%.%?!…]"

-- ---------------------------------------------------------------------------
-- Background speaker
-- ---------------------------------------------------------------------------
-- Spawns ONE long-lived child process that reads lines from stdin and speaks
-- them. io.popen with "w" gives us a write handle; writing a line is cheap and
-- non-blocking as long as the pipe buffer is not full, which is why we keep the
-- queue drained by the child rather than sleeping in the hook.
--
-- Swap `tts_command` for whatever you use (espeak, say, a curl to an HTTP TTS
-- endpoint, a socket writer, ...). The important part is that nothing below ever
-- waits for audio to finish.
local function new_speaker()
    local tts_command = "espeak -q --stdin 2>/dev/null"
    local ok, handle = pcall(io.popen, tts_command, "w")
    if not ok or not handle then
        return nil
    end
    return {
        handle = handle,
        write = function(self, text)
            -- pcall: a dead child must not surface as a stream error.
            pcall(function()
                self.handle:write(text .. "\n")
                self.handle:flush()
            end)
        end,
        close = function(self)
            pcall(function()
                self.handle:close()
            end)
        end,
    }
end

-- ---------------------------------------------------------------------------
-- Handler state (fresh per response: on_start resets it)
-- ---------------------------------------------------------------------------
local pending = ""   -- text accumulated since the last sentence boundary
local speaker = nil

-- ---------------------------------------------------------------------------
-- [BACKPRESSURE] Speech pacing
-- ---------------------------------------------------------------------------
-- We cannot ask espeak when it finished speaking, so we ESTIMATE: every sentence
-- handed to the child gets a finish time derived from its length. on_drain()
-- reports "still busy" until that estimate expires, which is what makes the core
-- park instead of racing ahead of the voice. Tune SPEECH_CPS to your voice.
local SPEECH_CPS = 14      -- characters per second (speaks clearly, ~14 chars/s)
local busy_until = 0       -- monotonic timestamp when speech should be done

--- Monotonic-ish clock, resolved once. Falls back to os.clock() without socket.
local _now
local function now()
    if _now then return _now() end
    local ok, sock = pcall(require, "socket")
    if ok and type(sock.gettime) == "function" then
        _now = sock.gettime
    else
        _now = os.clock
    end
    return _now()
end

--- Hand one sentence to the speaker and record when it should be finished.
local function hand_over(text)
    speaker:write(text)
    busy_until = now() + (#text / SPEECH_CPS)
end

--- Speak everything buffered up to now, splitting on sentence boundaries.
-- @param force boolean flush even an incomplete trailing sentence
local function drain(force)
    if not speaker then return end
    while true do
        -- Take the shortest sentence-sized slice available.
        local s, e = pending:find(SENTENCE_END)
        if s then
            local sentence = pending:sub(1, e):gsub("^%s+", ""):gsub("%s+$", "")
            pending = pending:sub(e + 1)
            if #sentence > 0 then
                hand_over(sentence)
            end
        elseif force then
            break
        else
            break
        end
    end
    if force and #pending > 0 then
        local tail = pending:gsub("^%s+", ""):gsub("%s+$", "")
        pending = ""
        if #tail > 0 then hand_over(tail) end
    end
end

-- ---------------------------------------------------------------------------
-- Hooks
-- ---------------------------------------------------------------------------

--- Called once, lazily, on the FIRST text token of a response.
function M.on_start()
    pending = ""
    speaker = new_speaker()
end

--- Called with each final-text fragment. Must return fast.
function M.on_chunk(text)
    if type(text) ~= "string" or text == "" then return end
    -- Strip command markers / code fences: reading Lua source aloud is noise.
    text = text:gsub("|||%s*COMMAND%s*|||", " ")
    pending = pending .. text
    -- Only speak complete sentences; leave the tail buffered.
    drain(false)
    -- BACKPRESSURE: if audio is still playing, ask the core to pause feeding us
    -- until on_drain() reports caught up. This is what stops generation from
    -- racing ahead of the voice. Returning true means "keep going".
    if busy_until > now() then return false end
    return true
end

--- Polled by the core every poll_interval seconds while we are parked.
-- Truthy = caught up (resume emitting), falsy = still speaking (keep waiting).
-- Must stay cheap: it is called in a loop, so never sleep in here either.
function M.on_drain()
    return now() >= busy_until
end

--- Called after the stream ends (printer flush). Release the tail and the child.
-- NOTE: the core already ran its final bounded drain wait BEFORE calling this,
-- so everything queued during streaming has had its say. What is flushed right
-- here is fire-and-forget by nature.
function M.on_finish()
    drain(true)
    if speaker then
        speaker:close()
        speaker = nil
    end
    pending = ""
    busy_until = 0
end

-- Reserved. Returning anything other than (true, table) changes nothing.
-- function M.on_tool_call(call, ctx)
--     return nil
-- end

return M