#!/bin/bash
# Regression (docs/bugs.md), compared with GNU make:
#   - $(abspath) is textual: a path whose directory does not exist is made
#     absolute, and . and .. are taken out (it used Cwd::abs_path, which
#     needs the directory and resolves symbolic links).
#   - `out.h: FORCE` with `FORCE:` (no recipe) in a sub-make under -j: the
#     relay dropped the missing prerequisite and the job master judged out.h
#     by its time alone, so a write-if-changed header was never remade.
set -u
SMAK=${SMAK:-$(cd "$(dirname "$0")/.." && pwd)/smak}
command -v make >/dev/null || { echo "SKIP: GNU make not installed"; exit 77; }
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT; cd "$d"
unset USR_SMAK_OPT MAKEFLAGS
fail=0
pass() { echo "PASS: $*"; }
failed() { echo "FAIL: $*"; fail=1; }

# --- abspath
mkdir -p a/real; ln -s real a/link
cat > a/Makefile <<'EOF'
all:
	@echo "[$(abspath nothere/b)] [$(abspath ./x/../y)] [$(abspath /p//q/../r/.)] [$(abspath .)] [$(abspath /)] [$(abspath link/..)]"
EOF
want=$(make -s -C a 2>/dev/null)
for j in "" -j2; do
    got=$(cd a && timeout 60 $SMAK -s $j 2>/dev/null)
    [ "$got" == "$want" ] && pass "abspath ${j:-seq}" || failed "abspath ${j:-seq}: make '$want', smak '$got'"
done
got=$(timeout 60 $SMAK -s -C a 2>/dev/null)
[ "$got" == "$want" ] && pass "abspath under -C" || failed "abspath under -C: make '$want', smak '$got'"

# --- FORCE in a sub-make
mkdir -p f/sub
printf 'all:\n\t$(MAKE) -C sub all\n' > f/Makefile
cat > f/sub/Makefile <<'EOF'
all: prog
prog: obj.o
	cp obj.o prog
obj.o: out.h
	cp out.h obj.o
out.h: FORCE
	@cat ../value > out.h.new; if cmp -s out.h.new out.h; then rm -f out.h.new; else mv -f out.h.new out.h; fi
FORCE:
EOF
cd f
for j in "" -j1 -j8; do
    rm -f sub/out.h sub/obj.o sub/prog
    echo one > value; timeout 60 $SMAK $j >/dev/null 2>&1
    echo two > value; timeout 60 $SMAK $j >/dev/null 2>&1
    got=$(cat sub/prog 2>/dev/null)
    [ "$got" == two ] && pass "FORCE remakes the header ${j:-seq}" || failed "FORCE ${j:-seq}: prog says '$got', want two"
    # unchanged header: nothing after it is rebuilt
    before=$(stat -c %Y.%y sub/obj.o 2>/dev/null)
    out=$(timeout 60 $SMAK $j 2>/dev/null | grep '^cp ')
    after=$(stat -c %Y.%y sub/obj.o 2>/dev/null)
    [ -z "$out" ] && [ "$before" == "$after" ] && pass "unchanged header: no rebuild ${j:-seq}" \
        || failed "unchanged header ${j:-seq}: ran '$out'"
done
cd ..

exit $fail
