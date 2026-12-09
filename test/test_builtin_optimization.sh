#!/bin/bash
# Test that recursive smak -C calls use built-in optimization
# Built-in commands (rm, mv, recursive smak -C) are handled in-process
# even in parallel mode, to track file-system changes properly.

echo "Testing built-in recursive call optimization..."
echo ""

cd "$(dirname "$0")"

# Clean up stale job-server connections and cache that could cause hangs or skipped targets
rm -f .smak.connect
rm -f /tmp/${USER:-dkc}/smak/smak-jobserver-*.port 2>/dev/null
rm -f /tmp/${USER:-dkc}/smak/test/state.cache 2>/dev/null

# Create test structure
mkdir -p subdir1 subdir2 subdir3

cat > subdir1/Makefile << 'SUBMAKE'
all:
	@echo "Building in subdir1"

clean:
	@echo "Cleaning subdir1"
	@rm -f *.o
SUBMAKE

cat > subdir2/Makefile << 'SUBMAKE'
all:
	@echo "Building in subdir2"

clean:
	@echo "Cleaning subdir2"
	@rm -f *.o
SUBMAKE

cat > subdir3/Makefile << 'SUBMAKE'
all:
	@echo "Building in subdir3"

clean:
	@echo "Cleaning subdir3"
	@rm -f *.o
SUBMAKE

cat > Makefile.builtin-test << 'MAINMAKE'
all:
	${USR_SMAK_SCRIPT:-smak} -C subdir1 all && ${USR_SMAK_SCRIPT:-smak} -C subdir2 all && ${USR_SMAK_SCRIPT:-smak} -C subdir3 all

clean:
	${USR_SMAK_SCRIPT:-smak} -C subdir1 clean && ${USR_SMAK_SCRIPT:-smak} -C subdir2 clean && ${USR_SMAK_SCRIPT:-smak} -C subdir3 clean
MAINMAKE

# Run test - built-ins should be used under -j (the job-master forks the
# sub-makes), so SMAK_ASSERT_NO_SPAWN should NOT trigger. A sequential
# build runs them as real sub-makes, as GNU make does (MAKELEVEL, MAKEFLAGS,
# "smak[1]:" messages): there the sub-makes' output is what is checked.
case " ${USR_SMAK_OPT:-} " in
    *" -j"[1-9]*|*" -j "[1-9]*|*" --jobs"*) parallel=1 ;;
    *) parallel=0 ;;
esac
if [ $parallel = 1 ]; then
    SMAK_ASSERT_NO_SPAWN=1 ${USR_SMAK_SCRIPT:-smak} -f Makefile.builtin-test clean 2>&1
    result=$?
else
    out=$(${USR_SMAK_SCRIPT:-smak} --no-print-directory -f Makefile.builtin-test clean 2>&1)
    result=$?
    echo "$out"
    for n in 1 2 3; do
        echo "$out" | grep -qx "Cleaning subdir$n" || result=1
    done
fi

# Cleanup
rm -rf subdir1 subdir2 subdir3 Makefile.builtin-test

if [ $result -eq 0 ]; then
    echo ""
    echo "✓ Built-ins used (SMAK_ASSERT_NO_SPAWN passed)"
    exit 0
else
    echo ""
    echo "✗ Built-ins NOT used (SMAK_ASSERT_NO_SPAWN failed)"
    exit 1
fi
