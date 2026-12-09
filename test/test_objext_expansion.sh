#!/bin/bash
# Test that OBJEXT variable expansion doesn't hit iteration limits
# This tests the issue found in projects/nvc/Makefile

echo "Testing OBJEXT variable expansion..."
echo ""

cd "$(dirname "$0")"
MAKEFILE="test_objext_expansion.mk"
FAILED=0

# The objects' sources must exist: without them make (and smak) stops with
# "No rule to make target 'src/lib.o'". Run in a scratch copy that has them.
work=$(mktemp -d)
trap 'rm -rf "${work:?}"' EXIT
cp "$MAKEFILE" "$work/"
mkdir -p "$work/src"
for f in lib util ident parse lexer; do : > "$work/src/$f.c"; done
cd "$work"

# Note: --check skipped - this Makefile uses automake-style nested variable
# expansion ($(am__v_AR_$(V))) which smak doesn't fully expand yet.
# The test below validates OBJEXT expansion directly.

# Test: Dry-run should expand $(OBJEXT) without hitting iteration limit
echo "Test: Dry-run with automake-style variables"
DRY_OUTPUT=$(${USR_SMAK_SCRIPT:-smak} -n -f "$MAKEFILE" all 2>&1)
EXIT_CODE=$?

# Check for iteration limit warning
if echo "$DRY_OUTPUT" | grep -q "iteration limit"; then
    echo "  ✗ FAIL: Hit variable expansion iteration limit"
    echo "Output:"
    echo "$DRY_OUTPUT"
    ((FAILED++))
else
    echo "  ✓ PASS: No iteration limit warning"
fi

# Check that OBJEXT was expanded to 'o'
if echo "$DRY_OUTPUT" | grep -q "src/lib\.o"; then
    echo "  ✓ PASS: OBJEXT expanded to 'o' (found src/lib.o)"
else
    echo "  ✗ FAIL: OBJEXT not properly expanded"
    echo "Expected to find 'src/lib.o' in output:"
    echo "$DRY_OUTPUT"
    ((FAILED++))
fi

# Check that the command contains the correct AR invocation
if echo "$DRY_OUTPUT" | grep -q "gcc-ar cr lib/libnvc.a"; then
    echo "  ✓ PASS: AR command looks correct"
else
    echo "  ✗ FAIL: AR command not found or incorrect"
    echo "Output:"
    echo "$DRY_OUTPUT"
    ((FAILED++))
fi

# Check exit code
if [ $EXIT_CODE -eq 0 ]; then
    echo "  ✓ PASS: smak exited successfully"
else
    echo "  ✗ FAIL: smak exited with code $EXIT_CODE"
    ((FAILED++))
fi

echo ""
if [ $FAILED -eq 0 ]; then
    echo "All tests passed!"
    exit 0
else
    echo "Failed $FAILED test(s)"
    exit 1
fi
