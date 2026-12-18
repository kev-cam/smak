#!/bin/bash
# Regression: a chain of two suffix rules whose first source is found
# through an absolute VPATH.  automake's out-of-tree build of nvc:
#     VPATH = /abs/path/to/nvc          (srcdir, absolute)
#     .SUFFIXES: .c .cxx .l .o .obj
#     .l.c:  ; ... $(YLWRAP) $< ...     (src/lexer.l is in the source tree)
#     .c.o:  ; $(COMPILE) -c -o $@ $<
# src/lexer.o has no src/lexer.c anywhere, so it is made from src/lexer.l in
# two steps.  can_build_from_suffix_rule put the makefile's directory in
# front of what VPATH had resolved; with an absolute VPATH that named no
# file and no chain was found: "No rule to make target 'src/lexer.o'".
# Beside automake's `src/lexer.o: src/$(am__dirstamp)` (a rule for it with
# no recipe) `smak src/lexer.o` said nothing and exited 0 without making
# it, and the build failed later at `ar: src/lexer.o: No such file or
# directory`.  A relative VPATH (`VPATH = ../src`) worked.
#   - the object and the intermediate source, by name and through a
#     library that needs the object
#   - VPATH absolute (also with the dirstamp rule), relative, and the
#     source in the build directory
#   - the makefile somewhere else (-f mk/Makefile): the source is looked for
#     from the working directory, not beside the makefile
#   - seq and -j, twice (the second run does nothing)
# Found building nvc from scratch (2026-12-17).
set -u
SMAK=${SMAK:-$(cd "$(dirname "$0")/.." && pwd)/smak}
command -v make >/dev/null || { echo "SKIP: GNU make not installed"; exit 77; }
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT; cd "$d"
unset USR_SMAK_OPT
fail=0

mkdir -p s/src
echo 'lexer source' > s/src/lexer.l
echo 'plain source' > s/src/plain.c

makefile() {  # the VPATH line, or nothing
    cat <<EOF
$1
.SUFFIXES:
.SUFFIXES: .c .l .o
all: lib.a
lib.a: src/lexer.o src/plain.o
	@cat src/lexer.o src/plain.o > \$@; echo "archived"
.l.c:
	@mkdir -p src; sed 's/^/from-l: /' \$< > \$@; echo "lex \$@"
.c.o:
	@mkdir -p src; sed 's/^/obj: /' \$< > \$@; echo "cc \$@"
EOF
}
mkdir -p abs rel stamp here/src dashf/src dashf/mk
makefile "VPATH = $d/s" > abs/Makefile
makefile "VPATH = ../s" > rel/Makefile
makefile "VPATH = $d/s" > stamp/Makefile
cat >> stamp/Makefile <<'EOF'
src/lexer.o: src/.dirstamp
src/.dirstamp:
	@mkdir -p src; : > $@
EOF
makefile "" > here/Makefile
cp s/src/lexer.l s/src/plain.c here/src/
makefile "" > dashf/mk/Makefile
cp s/src/lexer.l s/src/plain.c dashf/src/

# what a goal leaves behind: the files made and what the library holds
state() {
    ( cd "$1" && for f in src/lexer.o src/plain.o lib.a; do
          [ -f $f ] && echo "$f: $(tr '\n' '|' < $f)"; done )
}
clean() { ( cd "$1" && rm -f lib.a src/*.o; case "$1" in here|dashf) ;; *) rm -rf src ;; esac ); rm -f "$1"/src/lexer.c; }

check() {  # name, dir, goal...
    local name=$1 dir=$2; shift 2
    local want wrc got rc j
    clean "$dir"
    ( cd "$dir" && make "$@" ) > make.out 2>&1; wrc=$?
    want="rc=$wrc $(state "$dir")"
    for j in "" "-j1" "-j2"; do
        clean "$dir"
        ( cd "$dir" && timeout 120 $SMAK $j "$@" ) > smak.out 2>&1 < /dev/null; rc=$?
        got="rc=$rc $(state "$dir")"
        if [ "$got" == "$want" ] && [ -n "$(state "$dir")" ]; then
            echo "PASS: $name ${j:-seq}"
        else
            echo "FAIL: $name ${j:-seq}"; echo "  make: $want"; echo "  smak: $got"
            sed 's/^/    /' smak.out | head -6; fail=1
        fi
        # again: nothing to do, nothing made twice
        ( cd "$dir" && timeout 120 $SMAK $j "$@" ) > smak2.out 2>&1 < /dev/null; rc=$?
        if [ $rc -eq 0 ] && ! grep -q '^lex \|^cc \|^archived' smak2.out; then
            echo "PASS: $name, second run ${j:-seq}"
        else
            echo "FAIL: $name, second run ${j:-seq} (rc $rc)"; sed 's/^/    /' smak2.out | head -6; fail=1
        fi
    done
}

for v in abs rel stamp here; do
    check "$v: object through .l -> .c -> .o" $v src/lexer.o
    check "$v: library that needs it" $v all
done
check "dashf: object, makefile in another directory" dashf -f mk/Makefile src/lexer.o
check "dashf: library, makefile in another directory" dashf -f mk/Makefile all

# the intermediate by name (make keeps a file named as a goal)
for v in abs rel; do
    for j in "" "-j2"; do
        clean $v
        ( cd $v && timeout 120 $SMAK $j src/lexer.c ) > smak.out 2>&1 < /dev/null; rc=$?
        if [ $rc -eq 0 ] && [ "$(cat $v/src/lexer.c 2>/dev/null)" == "from-l: lexer source" ]; then
            echo "PASS: $v: src/lexer.c as a goal ${j:-seq}"
        else
            echo "FAIL: $v: src/lexer.c as a goal ${j:-seq} (rc $rc)"; sed 's/^/    /' smak.out | head -6; fail=1
        fi
    done
done
exit $fail
