# scripts/luapath.sh
# Canonical LUA_PATH / LUA_CPATH generator (AUDIT.md A4, structural half).
#
# This file is meant to be SOURCED, not executed:
#     . "$AGENT_HOME/scripts/luapath.sh"
#     luapath_export runtime "$PROJECT_ROOT" "$AGENT_HOME" "$LUA_VERSION"
#
# It has no shebang-side-effects and performs no work at source time beyond
# defining the function. Sourcing it twice is harmless.
#
# WHY THIS EXISTS
# Before this file, e-va (runtime) and run_tests.sh (tests) each built their own
# LUA_PATH string inline. The two lists had drifted: tests lacked .e-va-conf,
# runtime lacked the per-module directories. A module that resolved fine under
# tests could fail to resolve at runtime, or worse, resolve to a DIFFERENT file.
# Generating both from one function makes that drift structurally impossible.
#
# PRECEDENCE CONTRACT (do not reorder without re-reading AUDIT.md A4)
#   runtime : $PROJECT_ROOT/.e-va-conf/?.lua FIRST, then $AGENT_HOME entries.
#             This reproduces today's e-va behaviour exactly. Note that the
#             historical runtime list uses PROJECT_ROOT/.e-va-conf (the working
#             directory's override), NOT $AGENT_HOME/.e-va-conf. Both are kept
#             below: PROJECT_ROOT first (unchanged precedence), $AGENT_HOME as
#             an additional fallback so a deployed core can carry its own
#             override directory.
#   tests   : $PROJECT_ROOT/?.lua FIRST, then the per-module directories in the
#             same order run_tests.sh has always used.
#
# BOTH modes include protocol/?.lua and protocol/?/init.lua: protocol/markers.lua
# (AUDIT.md A1) is required from runtime and from tests alike, so omitting it
# from either mode would break require('protocol.markers').

# Escape nothing here: the values are plain shell strings handed to export.
# Lua's ';' separator is preserved verbatim, and the trailing ';;' keeps the
# system default paths reachable, exactly as the previous inline exports did.

luapath_export() {
    # Usage: luapath_export <mode> <project_root> <agent_home> <lua_version>
    #   mode         : "runtime" | "tests"
    #   project_root : absolute path to the working project (cwd for tests)
    #   agent_home   : absolute path to the installed core (AGENT_HOME)
    #   lua_version  : major.minor, e.g. "5.4"
    local mode="$1"
    local project_root="$2"
    local agent_home="$3"
    local lua_version="$4"

    if [ -z "$mode" ] || [ -z "$project_root" ] || [ -z "$agent_home" ] || [ -z "$lua_version" ]; then
        echo "[luapath_export] usage: luapath_export <runtime|tests> <project_root> <agent_home> <lua_version>" >&2
        return 2
    fi

    # Per-module search directories shared by both modes. Order matters only for
    # tests mode, where it must match the historical run_tests.sh sequence.
    local modules="tools agent utils multi_stage_executor patcher"

    local lua_path=""
    local lua_cpath=""

    case "$mode" in
        runtime)
            # --- unchanged precedence: project-local override wins -------------
            lua_path="${project_root}/.e-va-conf/?.lua"
            lua_path="${lua_path};${agent_home}/?.lua"
            lua_path="${lua_path};${agent_home}/?/init.lua"
            # --- protocol/ (AUDIT A1) ------------------------------------------
            lua_path="${lua_path};${agent_home}/protocol/?.lua"
            lua_path="${lua_path};${agent_home}/protocol/?/init.lua"
            # --- vendored rocks ------------------------------------------------
            lua_path="${lua_path};${agent_home}/lua_modules/share/lua/${lua_version}/?.lua"
            lua_path="${lua_path};${agent_home}/lua_modules/share/lua/${lua_version}/?/init.lua"
            # --- trailing ';;' = fall back to Lua's default paths --------------
            lua_path="${lua_path};;"

            lua_cpath="${agent_home}/?.so"
            lua_cpath="${lua_cpath};${agent_home}/lua_modules/lib/lua/${lua_version}/?.so"
            lua_cpath="${lua_cpath};;"
            ;;

        tests)
            # --- unchanged precedence: project root first ----------------------
            lua_path="${project_root}/?.lua"
            lua_path="${lua_path};${project_root}/?/init.lua"
            # --- per-module dirs, in the historical run_tests.sh order ---------
            local mod
            for mod in $modules; do
                lua_path="${lua_path};${project_root}/${mod}/?.lua"
                lua_path="${lua_path};${project_root}/${mod}/?/init.lua"
            done
            # --- protocol/ (AUDIT A1) ------------------------------------------
            lua_path="${lua_path};${project_root}/protocol/?.lua"
            lua_path="${lua_path};${project_root}/protocol/?/init.lua"
            # --- vendored rocks ------------------------------------------------
            lua_path="${lua_path};${project_root}/lua_modules/share/lua/${lua_version}/?.lua"
            lua_path="${lua_path};${project_root}/lua_modules/share/lua/${lua_version}/?/init.lua"
            lua_path="${lua_path};;"

            lua_cpath="${project_root}/?.so"
            lua_cpath="${lua_cpath};${project_root}/lua_modules/lib/lua/${lua_version}/?.so"
            lua_cpath="${lua_cpath};;"
            ;;

        *)
            echo "[luapath_export] unknown mode: '$mode' (expected 'runtime' or 'tests')" >&2
            return 2
            ;;
    esac

    export LUA_PATH="$lua_path"
    export LUA_CPATH="$lua_cpath"
    return 0
}

# Optional convenience: dump the resolved values for debugging.
#   luapath_show
luapath_show() {
    echo "LUA_PATH=${LUA_PATH}"
    echo "LUA_CPATH=${LUA_CPATH}"
}