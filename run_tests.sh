#!/bin/bash
PROJECT_ROOT="$(pwd)"
# Load .env file if it exists (parse KEY=VALUE lines and export them)
if [ -f "$PROJECT_ROOT/.env" ]; then
  while IFS='=' read -r key value; do
    # Skip comments and empty lines (POSIX-compatible)
    case "$key" in
      ''|\#*) continue ;;
    esac
    # Trim whitespace
    key=$(echo "$key" | tr -d '[:space:]')
    value=$(echo "$value" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    # Skip if key is empty after trimming
    [ -z "$key" ] && continue
    # Remove surrounding quotes from value
    value=$(echo "$value" | sed 's/^"//;s/"$//;s/^'\''//;s/'\''$//')
    export "$key=$value"
  done < "$PROJECT_ROOT/.env"
  echo ">>> Loaded .env file"
fi
# Default test environment variables (override with real ones if set)
export LLM_API_KEY="${LLM_API_KEY:-test_api_key_placeholder}"
export LLM_BASE_URL="${LLM_BASE_URL:-http://localhost:8000/v1/chat/completions}"
export LLM_MODEL="${LLM_MODEL:-test-model}"
LUA_VERSION=$(lua -v 2>&1 | awk '{print $2}' | cut -d. -f1,2)
# [AUDIT A4] Canonical LUA_PATH/LUA_CPATH generator. Sourcing ONE script for both the
# runtime (e-va) and the test harness makes drift between the two lists structurally
# impossible. 'tests' mode keeps PROJECT_ROOT first and appends the per-module dirs
# (tools, agent, utils, multi_stage_executor, patcher) in the historical order.
. "$PROJECT_ROOT/scripts/luapath.sh"
luapath_export tests "$PROJECT_ROOT" "$PROJECT_ROOT" "$LUA_VERSION"
# Reset coverage stats to avoid stale entries from previous runs
rm -f luacov.stats.out luacov.report.out
# --- CLI parsing ---------------------------------------------------------
# Flags: --no-coverage / --coverage toggle luacov collection. Everything else
# is a positional selector: either a test file path or a module name filter.
# With no selectors at all the whole suite runs, exactly as before.
COVERAGE_FLAG="--coverage"
RUN_COVERAGE=1
SELECTORS=()
for arg in "$@"; do
  case "$arg" in
    --no-coverage|--nocov) COVERAGE_FLAG="--no-coverage"; RUN_COVERAGE=0 ;;
    --coverage)            COVERAGE_FLAG="--coverage";    RUN_COVERAGE=1 ;;
    *)                     SELECTORS+=("$arg") ;;
  esac
done
# Auto-discover all test files in __tests/ or __tests__/ directories
discover_test_files() {
  find . -type f -name "*.lua" \( -path "*/__tests/*.lua" -o -path "*/__tests__/*.lua" \) -not -path "./lua_modules/*" | sort
}
# Module filter: keep only the tests owned by the given module directory.
# Two independent sources are matched:
#   1. ./<mod>/__tests__/... and ./<parent>/<mod>/__tests__/...  (nested suites)
#   2. ./__tests__/<any file whose basename mentions <mod>>       (root suite)
# Source 2 matches on the BASENAME, not on a '<mod>*' prefix: root test files are
# named test_<topic>.lua (test_utils_utf8_truncate.lua, test_config_env_loader.lua),
# so a prefix rule would never match and './run_tests.sh utils' would select
# nothing. Substring matching is deliberate -- it is the only mapping that works
# for this naming scheme.
# Reserved selector 'root' selects the whole root __tests__ directory.
filter_by_module() {
  local mod="$1"
  if [ "$mod" = "root" ]; then
    discover_test_files | grep -E "^.\/__tests__/[^/]+\.lua$" || true
    return
  fi
  discover_test_files | grep -E "^\.(.*/)?${mod}/(__tests|__tests__)/|^.\/__tests__/[^/]*${mod}[^/]*\.lua$" || true
}
if [ ${#SELECTORS[@]} -eq 0 ]; then
  # No selectors: run the entire suite (behaviour unchanged)
  TEST_FILES=$(discover_test_files)
  if [ -z "$TEST_FILES" ]; then
    echo ">>> No test files found in __tests/ directories."
    exit 1
  fi
  echo ">>> Discovered test files:"
  echo "$TEST_FILES"
  echo ""
  LUA_INIT="dofile('$PROJECT_ROOT/test_shim.lua')" \
    ./lua_modules/bin/busted $COVERAGE_FLAG $TEST_FILES
  OVERALL_STATUS=$?
else
  # Selectors provided: run each one through busted
  for arg in "${SELECTORS[@]}"; do
    if [ -f "$arg" ]; then
      echo ">>> Running busted test: $arg"
      LUA_INIT="dofile('$PROJECT_ROOT/test_shim.lua')" \
        ./lua_modules/bin/busted $COVERAGE_FLAG "$arg"
    else
      FILTERED=$(filter_by_module "$arg")
      if [ -z "$FILTERED" ]; then
        echo ">>> No test files matched module filter: $arg"
        OVERALL_STATUS=1
        continue
      fi
      echo ">>> Running tests for module '$arg':"
      echo "$FILTERED"
      echo ""
      LUA_INIT="dofile('$PROJECT_ROOT/test_shim.lua')" \
        ./lua_modules/bin/busted $COVERAGE_FLAG $FILTERED
    fi
    STATUS=$?
    if [ $STATUS -ne 0 ]; then
      OVERALL_STATUS=$STATUS
    fi
  done
fi
# Generate the coverage report only when coverage was actually collected
if [ "$RUN_COVERAGE" -eq 1 ]; then
  echo ">>> Generating coverage report..."
  ./lua_modules/bin/luacov
  echo "========================================="
  echo "Coverage Summary:"
  grep -E "^/home|^\.e-va|^config|^test_file|^-+$|^Total" luacov.report.out 2>/dev/null | \
    sed "s|^$PROJECT_ROOT/||" | \
    awk '!seen[$1]++' || echo "(no coverage data)"
  echo "========================================="
else
  echo ">>> Coverage disabled (--no-coverage)."
fi
exit $OVERALL_STATUS