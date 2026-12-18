#!/bin/bash
# Regression: target-specific exported variables of a sub-make's targets
# under -j.
#     debug: export CFLAGS = -g
#     debug:
#             $(MAKE) prog
# A sub-make relays its jobs to the job-master, whose workers run them with
# the sub-make's environment (CHILD_ENV) and knew nothing of what a target
# exports for its own recipe: `mid: export Z = tsv` reached `$(Z)` in mid's
# recipe and not its environment.  A recipe that is itself `$(MAKE) goal`
# then started the inner make without the variable, and the inner goal was
# built without it, with no message.  (Before the relay stopped expanding
# such a line in place, the value reached `$(CFLAGS)` of the inner goal by
# that road, and never the environment.)
#   - an exported target-specific variable in the environment of the
#     target's recipe and of its prerequisites' recipes, not of other
#     targets'; one that overrides a global export
#   - through a recipe that is `$(MAKE) goal`, into the inner make's
#     variables and its jobs' environment
#   - a target-specific variable that is not exported stays out of both
# Found reviewing the order-only fix of 2026-12-17.
set -u
SMAK=${SMAK:-$(cd "$(dirname "$0")/.." && pwd)/smak}
command -v make >/dev/null || { echo "SKIP: GNU make not installed"; exit 77; }
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT; cd "$d"
unset USR_SMAK_OPT CFLAGS Z G
fail=0

mkdir shapes
shape() { mkdir -p "shapes/$1"; cat > "shapes/$1/Makefile"; }

shape own-recipe <<'EOF'
top:
	@$(MAKE) --no-print-directory mid
mid: export Z = tsv
mid:
	@echo "Z=$(Z) envZ=$$Z" > log
EOF

shape prerequisites <<'EOF'
export G = global
top:
	@$(MAKE) --no-print-directory mid other
mid: export Z = tsv
mid: export G = for-mid
mid: pre
	@echo "Z=$(Z) envZ=$$Z G=$$G" > log
pre:
	@echo "pre envZ=$$Z G=$$G" > log.pre
other:
	@echo "other envZ=$$Z G=$$G" > log.other
EOF

shape inner-make <<'EOF'
top:
	@$(MAKE) --no-print-directory debug
debug: export CFLAGS = -g
debug:
	@$(MAKE) --no-print-directory prog
prog: a.o b.o
	@cat a.o b.o > prog
%.o:
	@echo "cc $(CFLAGS) env=$$CFLAGS $@" > $@
EOF

shape not-exported <<'EOF'
top:
	@$(MAKE) --no-print-directory debug
debug: CFLAGS = -g
debug:
	@$(MAKE) --no-print-directory prog
prog: a.o b.o
	@cat a.o b.o > prog
%.o:
	@echo "cc $(CFLAGS) env=$$CFLAGS $@" > $@
EOF

holds() { ( cd "$1" && find . -type f ! -name Makefile | sort | while read -r f; do
                echo -n "$f=$(tr '\n' '|' < "$f") "; done ); }
run() {  # shape, command...: the exit status and what the tree then holds
    local s=$1; shift
    rm -rf tree; cp -a "shapes/$s" tree
    ( cd tree && timeout 60 "$@" ) > run.out 2>&1 < /dev/null
    echo "rc=$? $(holds tree)"
}
for s in own-recipe prerequisites inner-make not-exported; do
    want=$(run $s make)
    for j in "" "-j1" "-j4"; do
        got=$(run $s $SMAK $j)
        if [ "$got" == "$want" ]; then
            echo "PASS: $s ${j:-seq}"
        else
            echo "FAIL: $s ${j:-seq}"; echo "  make: $want"; echo "  smak: $got"
            sed 's/^/    /' run.out | head -8; fail=1
        fi
    done
done
exit $fail
