#!/bin/bash
# -j: an order-only prerequisite that makes no file (2026-12-13).  The
# dispatcher took one as done only when its file existed or, if declared
# .PHONY, when it had run; a target with prerequisites and no recipe, or a
# recipe that writes no file (cmake's `<t>.dir/depend`), held every job
# waiting on it, and the job server's deadlock assertion killed it.  The
# build then exited 0.  Now such a target is done once it has run, and a
# job server that goes away before the build is over makes smak exit 2.
set -u
SMAK=${SMAK:-$(cd "$(dirname "$0")/.." && pwd)/smak}
d=$(mktemp -d); trap 'rm -rf "${d:?}"' EXIT; cd "$d" || exit 1
unset USR_SMAK_OPT
fail=0
ok()  { echo "PASS: $1"; }
bad() { echo "FAIL: $1"; fail=1; }
clean() { rm -f gen.h a.o b.o log; }

# 1. order-only prerequisite with prerequisites and no recipe
printf 'all: a.o b.o\na.o: | pre\n\ttouch $@\nb.o: | pre\n\ttouch $@\npre: gen.h\ngen.h:\n\ttouch $@\n' > Makefile
for j in 1 4; do
    clean
    timeout 60 $SMAK -j$j > log 2>&1; rc=$?
    if [ $rc = 0 ] && [ -e a.o ] && [ -e b.o ] && [ -e gen.h ] && [ "$(head -1 log)" = "touch gen.h" ]; then
        ok "recipe-less order-only prerequisite, -j$j"
    else bad "recipe-less order-only prerequisite, -j$j (rc=$rc)"; cat log; fi
done
out=$(timeout 60 $SMAK -j4 2>&1); rc=$?
if [ $rc = 0 ] && [ "$out" = "smak: Nothing to be done for 'all'." ]; then ok "no-op rerun"
else bad "no-op rerun (rc=$rc)"; echo "$out"; fi
clean
out=$(timeout 60 $SMAK -n -j4 2>&1); rc=$?
if [ $rc = 0 ] && [ "$out" = "$(printf 'touch gen.h\ntouch a.o\ntouch b.o')" ] && [ ! -e gen.h ]; then ok "-n -j4"
else bad "-n -j4 (rc=$rc)"; echo "$out"; fi

# 2. a recipe that writes no file (make does not ask it to)
printf 'all: a.o b.o\na.o: | gen.h\n\ttouch $@\nb.o: | gen.h\n\ttouch $@\ngen.h:\n\t@echo nofile\n' > Makefile
clean
timeout 60 $SMAK -j4 > log 2>&1; rc=$?
if [ $rc = 0 ] && [ -e a.o ] && [ -e b.o ] && [ ! -e gen.h ] && [ "$(head -1 log)" = nofile ]; then
    ok "order-only prerequisite whose recipe writes no file, -j4"
else bad "order-only prerequisite whose recipe writes no file, -j4 (rc=$rc)"; cat log; fi

# 3. cmake-style name with a recipe that writes no file, not declared phony
mkdir -p d
printf 'all: a.o b.o\na.o: | d/depend\n\ttouch $@\nb.o: | d/depend\n\ttouch $@\nd/depend: gen.h\n\t@echo dep-ran\ngen.h:\n\ttouch $@\n' > Makefile
clean
timeout 60 $SMAK -j4 > log 2>&1; rc=$?
if [ $rc = 0 ] && [ -e a.o ] && [ -e b.o ] && [ "$(sed -n 2p log)" = dep-ran ]; then
    ok "d/depend order-only prerequisite, -j4"
else bad "d/depend order-only prerequisite, -j4 (rc=$rc)"; cat log; fi

# 4. the job server dies mid-build (a recipe kills its worker's parent)
printf 'all: a.o b.o\na.o:\n\t@kill -9 $$(ps -o ppid= -p $$PPID)\n\tsleep 1\nb.o: a.o\n\ttouch $@\n' > Makefile
clean
timeout 60 $SMAK -j2 > log 2>&1; rc=$?
if [ $rc = 2 ] && grep -q 'job server exited before the build finished' log && [ ! -e b.o ]; then
    ok "lost job server: exit 2"
else bad "lost job server (rc=$rc)"; cat log; fi

exit $fail
