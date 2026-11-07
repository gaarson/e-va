#!/bin/bash
# ============================================================
# run_tests_docker.sh — Build, test, cleanup (no image residue)
# Usage: ./run_tests_docker.sh [test_file]
#   No args: runs all tests via ./run_tests.sh (coverage included)
#   With arg: runs specific test file/directory with busted
# ============================================================
PROJECT_ROOT="$(cd "$(dirname "$0")" && pwd)"
IMAGE_NAME="e-va-test-$$"  # PID suffix avoids collisions on parallel runs
DOCKERFILE="$PROJECT_ROOT/docker/Dockerfile.test"
BUILD_LOG="/tmp/e-va_docker_build_$$.log"
cleanup() {
    echo ""
    echo ">>> Cleaning up Docker image..."
    docker rmi -f "$IMAGE_NAME" 2>/dev/null || true
    rm -f "$BUILD_LOG"
}
trap cleanup EXIT
echo ">>> Building test image: $IMAGE_NAME"
docker build -t "$IMAGE_NAME" -f "$DOCKERFILE" "$PROJECT_ROOT" > "$BUILD_LOG" 2>&1
BUILD_STATUS=$?
if [ $BUILD_STATUS -ne 0 ]; then
    echo ">>> BUILD FAILED. Last 30 lines:"
    tail -30 "$BUILD_LOG"
    exit $BUILD_STATUS
fi
echo ">>> Build OK."
if [ $# -gt 0 ]; then
    TEST_TARGET="/opt/e-va/$1"
    echo ">>> Running busted: $TEST_TARGET"
    docker run --rm "$IMAGE_NAME" ./lua_modules/bin/busted --pattern='test_.*' "$TEST_TARGET"
else
    echo ">>> Running full test suite (./run_tests.sh)..."
    docker run --rm "$IMAGE_NAME"
fi
STATUS=$?
echo ""
if [ $STATUS -eq 0 ]; then
    echo ">>> ALL TESTS PASSED"
else
    echo ">>> TESTS FAILED (exit code $STATUS)"
fi
exit $STATUS
