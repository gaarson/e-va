--[[
============================================================================
[E-VA] CUSTOM KEYBINDINGS — EXAMPLE / TEMPLATE
============================================================================

THIS FILE IS A SAMPLE AND IS NEVER LOADED AUTOMATICALLY.

The loader only ever reads:

    <PROJECT_ROOT>/.e-va-conf/custom_keybindings.lua

so to activate anything below, copy this file to that exact name:

    cp .e-va-conf/custom_keybindings.example.lua \
       .e-va-conf/custom_keybindings.lua

With no such file present the feature is completely INERT: every key keeps
its builtin meaning and behaviour is byte-identical to having no keybinding
support at all.

----------------------------------------------------------------------------
WHAT CAN BE REBOUND
----------------------------------------------------------------------------

Two independent surfaces exist:

  1. CHAT MODE (the interactive prompt) — control bytes handled by
     ui/input/parser.lua. Only NON-PROTECTED bytes may be remapped:

         ctrl+a   (1)   beginning of line
         ctrl+e   (5)   end of line
         ctrl+k   (11)  kill to end of line
         ctrl+l   (12)  force a full redraw
         ctrl+u   (21)  clear the whole line
         ctrl+w   (23)  delete previous word

  2. STREAM TIME (while a model is generating) — configured DECLARATIVELY in
     config.lua, not in this file:

         cfg.KEYBINDINGS.stream.trigger      = 'esc' | 'ctrl+c' | 'f12'
                                            | 'ctrl+d ctrl+d'
         cfg.KEYBINDINGS.stream.double_tap_ms = 400

     The default 'esc' reproduces the historical behaviour exactly.

----------------------------------------------------------------------------
PROTECTED — MAY NEVER BE REMAPPED
----------------------------------------------------------------------------

These are owned by the engine; registration is refused with logger.error and
ui/input/parser.lua additionally refuses them defensively, because stealing
any of them could brick the interactive prompt permanently:

    Ctrl+C cancel        Ctrl+D submit      Enter / newline
    Backspace            ESC state machine  arrows (Up/Down/Left/Right)
    Home                 End

----------------------------------------------------------------------------
HANDLER CONTRACT
----------------------------------------------------------------------------

    handler(ctx) -> string | nil | table

      string : an action the input loop understands —
               'redraw' | 'submit' | 'cancel' | 'start_paste' | 'end_paste'
               Anything else is dropped with a warning.
      nil    : nothing happened (builtin behaviour stays in effect)
      table  : { action = <string>, consumed = <boolean> }
               consumed = true means "I handled this byte" even without an
               action, i.e. suppress the builtin fallback.

ctx contains: { byte, name, state, utf8, term_width }
  state : live input state (state.cur_line, state.cur_pos, state.lines ...)
  utf8  : utf8 helper module (char_count, insert_char_at, remove_char_at,
          delete_word_before, byte_pos_of_char)

A handler that raises can NEVER crash the pipeline: the error is logged and
execution falls back to the builtin branch for that byte.

----------------------------------------------------------------------------
SHAPE (a) — IMPERATIVE
----------------------------------------------------------------------------

Return a function; it receives (registry, utils, config, logger).
The registry handed over is a counting proxy around the real key_registry.

return function(registry, utils, config, logger)

    -- Remap Ctrl+W so it deletes to the start of the line instead of one word.
    registry.register(
        'ctrl+w',                       -- binding name
        'Delete to start of line',      -- description (required, string)
        'ctrl+w',                       -- usage hint (optional, defaults to name)
        function(ctx)                   -- handler
            ctx.state.cur_line = string.sub(ctx.state.cur_line, 1,
                ctx.utf8.byte_pos_of_char(ctx.state.cur_line, ctx.state.cur_pos) - 1)
            ctx.state.cur_pos = 1
            return 'redraw'
        end
    )

    -- A binding on a byte you do NOT want to fall through to the builtin.
    registry.register(
        'ctrl+q',
        'Swallow Ctrl+Q entirely',
        nil,
        function() return { consumed = true } end
    )

    -- Protected names are simply refused (logged, returns false):
    registry.register('ctrl+c', 'evil', nil, function() return 'cancel' end)

end
]]

-- ---------------------------------------------------------------------------
-- SHAPE (b) — DECLARATIVE TABLE MAP
--
-- name -> bare handler function, OR a table using any of these keys:
--     desc | description   (string, required)
--     usage                (string, optional)
--     handler | exec | fn  (function, required)
--
-- Entries are processed in SORTED name order, so duplicate-overwrite outcome
-- is deterministic. One malformed entry is skipped with logger.error while
-- the remaining ones still load.
-- ---------------------------------------------------------------------------

local EXAMPLES = {

    ['ctrl+l'] = {
        desc = 'Force a full redraw (same as builtin, shown for clarity)',
        handler = function(ctx) return 'redraw' end,
    },

    ['ctrl+u'] = function(ctx)
        ctx.state.cur_line = ""
        ctx.state.cur_pos  = 1
        return 'redraw'
    end,

    -- Deliberately broken on purpose: demonstrates that a bad entry is
    -- reported and skipped WITHOUT aborting the rest of the file.
    ['ctrl+e'] = { desc = 'no handler here' },
}

-- ---------------------------------------------------------------------------
-- To use shape (b), uncomment the next line and comment out the `return`
-- above (Lua files may only return once).
-- ---------------------------------------------------------------------------
return EXAMPLES