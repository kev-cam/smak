#!/bin/bash
# Regression, compared with GNU make; found building Verilator models
# (verilated.mk) with smak -j:
#   - A rule line indented with spaces (verilated.mk's
#     `  $(VM_PREFIX)__ALL.cpp: ...` inside ifneq) is an ordinary makefile
#     line; smak dropped it, so under -j the generated source was never made
#     and the archive was built without its object.
#   - A static pattern rule in an included file, after an extra
#     prerequisite line (`$(OBJS): X.mk`): $< was the extra prerequisite and
#     $* was empty (static-rule data keyed by the included file's name).
#   - Rules from a file included by an included file (Verilator's
#     test_regress/Makefile_obj -> Vtop.mk -> verilated.mk) were keyed by
#     the middle file, so smak never found them.
#   - VPATH set in an included file was ignored.
#   - A target whose recipe comes from a pattern rule without normal
#     prerequisites (`%.a: | %.tmp`) was never out of date; under -j, with
#     the archive up to date and its member deleted, the build deadlocked.
#   - $| (order-only prerequisites) was left unexpanded.
set -u
SMAK=${SMAK:-$(cd "$(dirname "$0")/.." && pwd)/smak}
command -v make >/dev/null || { echo "SKIP: GNU make not installed"; exit 77; }
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT; cd "$d"
unset USR_SMAK_OPT MAKEFLAGS
export SMAK_CACHE_DIR=off
fail=0
pass() { echo "PASS: $*"; }
failed() { echo "FAIL: $*"; fail=1; }
# output of a clean build, run by make and by smak in each mode (sorted:
# independent targets finish in any order under -j)
check() { # name dir clean-files...
    local name=$1 dir=$2; shift 2
    (cd "$dir" && rm -rf "$@")
    local want; want=$(cd "$dir" && make -s 2>&1 | sort)
    for j in "" -j1 -j4; do
        (cd "$dir" && rm -rf "$@")
        local got; got=$(cd "$dir" && timeout 60 $SMAK -s $j 2>&1 | grep -v '^[-/\\| ]*$' | sort)
        [ "$got" == "$want" ] && pass "$name ${j:-seq}" || failed "$name ${j:-seq}: make '$want', smak '$got'"
    done
}

# --- indented rule, in the main file and in an included one, in a conditional
mkdir ind; cd ind; touch x.cpp y.cpp
cat > inc.mk <<'EOF'
ifneq ($(P),1)
  lib__ALL.cpp: x.cpp y.cpp
	@echo gen $@; cat $^ > $@
  all_cpp: lib__ALL.cpp
endif
%.o: %.cpp
	@echo compile $@; test -f $<; touch $@
%.a:
	@echo "archive $@ [$^]"; test -f lib__ALL.o
lib.a: lib__ALL.o
EOF
printf 'all: lib.a\ninclude inc.mk\n' > Makefile
cd ..
check "indented rule in an included file" ind lib__ALL.cpp lib__ALL.o lib.a
mkdir ind2; cd ind2; touch x.cpp
printf 'all: g.o\nifneq ($(P),1)\n  g.cpp: x.cpp\n\t@echo gen $@; cp $< $@\nendif\n%%.o: %%.cpp\n\t@echo compile $@; test -f $<; touch $@\n' > Makefile
cd ..
check "indented rule in the main file" ind2 g.cpp g.o

# --- static pattern rule in an included file
mkdir st; cd st; touch a.c b.c
printf 'OBJS = a.o b.o\nall: $(OBJS)\ninclude inc.mk\n' > Makefile
printf '$(OBJS): Makefile\n%%.o: %%.c\n\t@echo "generic $@ $<"\n  $(OBJS): %%.o: %%.c\n\t@echo "cc -o $@ $< [$^] stem $*"; touch $@\n' > inc.mk
cd ..
check "static pattern rule in an included file" st a.o b.o

# --- nested include: top -> model.mk -> rules.mk (Makefile_obj's shape),
# with the driver's command form: -C dir -f FILE VAR=val goal
mkdir nest; cd nest; touch x.cpp
printf 'default: $(P)\ninclude $(P).mk\n' > Makefile_obj
printf 'all: $(P)\ninclude rules.mk\n$(P): $(P)__ALL.a\n\t@echo "link $@ [$^]"\n' > model.mk
printf '%s\n' 'OBJS = $(P)__ALL.o g.o' 'ifneq ($(PAR),1)' '  $(P)__ALL.cpp: x.cpp' '	@echo gen $@; cp $< $@' 'endif' '$(OBJS): rules.mk' '  $(OBJS): %.o: %.cpp' '	@echo "cc $@ $< stem $*"; test -f $<; touch $@' 'g.cpp:' '	@touch $@' '%.a: | %.tmp' '	@echo "archive $@ [$^] oo [$|]"; touch $@' '%.tmp:' '	@touch $@' '$(P)__ALL.a: $(OBJS)' > rules.mk
cd ..
nargs="-f Makefile_obj P=model model"
(cd nest && rm -f model__ALL.cpp model__ALL.o g.o g.cpp model__ALL.a model__ALL.tmp model)
want=$(make -s -C nest $nargs 2>&1 | grep -v Entering | sort)
for j in "" -j1 -j4; do
    (cd nest && rm -f model__ALL.cpp model__ALL.o g.o g.cpp model__ALL.a model__ALL.tmp model)
    got=$(timeout 60 $SMAK -s $j -C nest $nargs 2>&1 | grep -v '^[-/\\| ]*$' | grep -v Entering | sort)
    [ "$got" == "$want" ] && pass "nested include ${j:-seq}" || failed "nested include ${j:-seq}: make '$want', smak '$got'"
done

# --- VPATH set in an included file (verilated.mk: VPATH += $(VERILATOR_ROOT)/include)
mkdir -p vp/src; touch vp/src/a.c
printf 'OBJS = a.o\nall: $(OBJS)\ninclude inc.mk\n' > vp/Makefile
printf 'VPATH += src\n$(OBJS): %%.o: %%.c\n\t@echo "cc $@ $<"; touch $@\n' > vp/inc.mk
check "VPATH from an included file" vp a.o

# --- archive whose recipe is a prerequisite-less pattern rule
# (`%.a: | %.tmp` + `lib.a: a.o`): smak judged it never out of date, so a
# changed source rebuilt nothing; under -j, with the archive up to date and
# its member deleted, the binary waited for an archive nobody queued
# ("Deadlock detected").
mkdir ar; cd ar; touch a.c
printf 'prog: lib.a\n\t@echo link; touch $@\n%%.a: | %%.tmp\n\t@echo "ar [$^]"; touch $@\n%%.tmp:\n\t@touch $@\nlib.a: a.o\na.o: a.c\n\t@echo cc; touch $@\n' > Makefile
cd ..
for case in "changed source" "member deleted"; do
    for j in "" -j1 -j4; do
        (cd ar && make -s >/dev/null 2>&1)
        if [ "$case" = "changed source" ]; then touch -d '+1 second' ar/a.c; else rm -f ar/a.o; fi
        want="cc ar [a.o] link"
        got=$(cd ar && timeout 60 $SMAK -s $j 2>&1 | grep -v '^[-/\\| ]*$' | tr '\n' ' ' | sed 's/ $//')
        [ "$got" == "$want" ] && pass "archive, $case ${j:-seq}" || failed "archive, $case ${j:-seq}: make '$want', smak '$got'"
        touch -d '-1 second' ar/a.c 2>/dev/null
    done
done

# --- $|
mkdir oo; cd oo
printf 'all: lib.a out\n%%.a: | %%.tmp\n\t@echo "archive $@ [$^] oo [$|]"; touch $@\n%%.tmp:\n\t@touch $@\nlib.a: a.o\na.o:\n\t@touch $@\nd/.:\n\t@mkdir -p d\nout: a.o | d/. lib.tmp\n\t@echo "out [$^] oo [$|]"\n.PHONY: out\n' > Makefile
cd ..
check '$| order-only prerequisites' oo a.o lib.a lib.tmp d

exit $fail
