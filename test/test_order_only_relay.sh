#!/bin/bash
# Regression (docs/bugs.md, 2026-12-17, found building nvc from scratch on
# P620A), compared with GNU make:
#   - order-only prerequisites of a sub-make that relays its jobs to the job
#     server: nvc's `lib/std/X: x.vhd | bin/nvc` ran before bin/nvc existed.
#     Also: an order-only one that exists but is out of date, is only .PHONY,
#     has no rule, is reached through a recipe-less target or a pattern rule,
#     the sub-make's own target (`$(MAKE) $@`), a builtin recipe (mkdir).
#   - two-step suffix rules (.l -> .c -> .o) with an absolute VPATH, a vpath
#     directive, or `-f build/Makefile` found no source.
set -u
SMAK=${SMAK:-$(cd "$(dirname "$0")/.." && pwd)/smak}
command -v make >/dev/null || { echo "SKIP: GNU make not installed"; exit 77; }
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT; cd "$d"
unset USR_SMAK_OPT MAKEFLAGS
fail=0
pass() { echo "PASS: $*"; }
failed() { echo "FAIL: $*"; fail=1; }
T=$'\t'

# setup CASE: a fresh copy of case CASE in $d/run/CASE
setup() {
    local c=$1 r=$d/run/$1
    rm -rf "$r"; mkdir -p "$r"; cd "$r"
    case $c in
    basic|ooonly)
        { printf 'everything:\n\t$(MAKE) all-am\n'
          [ $c = basic ] && echo 'all-am: lib/X bin/nvc' || echo 'all-am: lib/X'
          printf 'bin/nvc:\n\tsleep 2; mkdir -p bin; touch bin/nvc\n'
          printf 'lib/X: x.vhd | bin/nvc\n\ttest -e bin/nvc\n\tmkdir -p lib; touch lib/X\n'; } > Makefile
        touch x.vhd ;;
    phony)
        printf '.PHONY: prep\neverything:\n\t$(MAKE) all-am\nall-am: lib/X\nlib/X: x.vhd | prep\n\tmkdir -p lib; touch lib/X\n' > Makefile
        touch x.vhd ;;
    norule)
        printf 'everything:\n\t$(MAKE) all-am\nall-am: lib/X\nlib/X: x.vhd | missing\n\tmkdir -p lib; touch lib/X\n' > Makefile
        touch x.vhd ;;
    exists)
        printf 'everything:\n\t$(MAKE) all-am\nall-am: lib/X\nlib/X: x.vhd | bin\n\tmkdir -p lib; touch lib/X\n' > Makefile
        mkdir bin; touch x.vhd ;;
    nested)
        mkdir sub
        printf 'all:\n\t$(MAKE) -C sub\n' > Makefile
        printf 'ifdef INNER\nlibX:\n\tsleep 1; touch libX\nY: | libX\n\ttouch Y\nelse\n.PHONY: libX\nall: libX\nlibX:\n\t$(MAKE) libX Y INNER=1\nendif\n' > sub/Makefile ;;
    stale)
        printf 'everything:\n\t$(MAKE) all-am\nall-am: lib/X bin/nvc\nbin/nvc: nvc.c\n\trm -f bin/nvc; sleep 2; mkdir -p bin; cp nvc.c bin/nvc\nlib/X: x.vhd | bin/nvc\n\ttest -e bin/nvc\n\tmkdir -p lib; touch lib/X\n' > Makefile
        mkdir -p bin lib; touch -d 2020-01-01 bin/nvc lib/X; touch nvc.c x.vhd ;;
    builtin)
        printf 'everything:\n\t$(MAKE) all-am\nall-am: o/sub\no:\n\tsleep 2; mkdir o\no/sub: | o\n\tmkdir o/sub\n' > Makefile ;;
    aggr)
        printf 'everything:\n\t$(MAKE) all-am\nall-am: lib/X bin/nvc\nbin/nvc:\n\tsleep 2; mkdir -p bin; touch bin/nvc\n.PHONY: tools\ntools: | bin/nvc\nlib/X: x.vhd | tools\n\ttest -e bin/nvc\n\tmkdir -p lib; touch lib/X\n' > Makefile
        touch x.vhd ;;
    implicit)
        printf 'everything:\n\t$(MAKE) all-am\nall-am: lib/a.X\nlib/%%.X: %%.vhd | %%.tool\n\ttest -e $*.tool\n\tmkdir -p lib; touch $@\n%%.tool:\n\tsleep 1; touch $@\n' > Makefile
        touch a.vhd ;;
    esac
}
# product CASE: the file a good build leaves
product() { case $1 in nested) echo sub/Y;; builtin) echo o/sub;; implicit) echo lib/a.X;; *) echo lib/X;; esac; }

for c in basic ooonly phony exists nested stale builtin aggr implicit; do
    setup $c; make -j8 >/dev/null 2>&1; grc=$?
    [ $grc = 0 ] && [ -e "$(product $c)" ] || { failed "$c: GNU make rc=$grc"; continue; }
    for j in -j1 -j8; do
        setup $c; timeout 60 $SMAK $j > log 2>&1; rc=$?
        if [ $rc = 0 ] && [ -e "$(product $c)" ]; then pass "$c $j"
        else failed "$c $j: rc=$rc, $(product $c) $([ -e "$(product $c)" ] || echo missing): $(tail -3 log | tr '\n' '|')"; fi
    done
done
# stale: the relink comes before lib/X's recipe
setup stale; timeout 60 $SMAK -j8 > log 2>&1
[ "$(grep -nE '^(rm -f bin/nvc|test -e bin/nvc)' log | cut -d: -f2 | cut -c1-4 | tr '\n' ' ')" == "rm - test " ] \
    && pass "stale: relink first" || failed "stale: order $(grep -E '^(rm|test|mkdir)' log | tr '\n' '|')"
# an order-only prerequisite nothing makes: no hang (GNU make stops with an error)
for j in -j1 -j8; do
    setup norule; timeout 60 $SMAK $j > log 2>&1; rc=$?
    [ $rc != 124 ] && pass "norule $j: no hang (rc=$rc)" || failed "norule $j: hangs"
done
# nothing to do on a second run
setup basic; timeout 60 $SMAK -j8 >/dev/null 2>&1; t0=$(stat -c %Y.%y lib/X); sleep 1
timeout 60 $SMAK -j8 > log 2>&1; rc=$?
[ $rc = 0 ] && [ "$(stat -c %Y.%y lib/X)" == "$t0" ] && pass "second run: nothing rebuilt" \
    || failed "second run: rc=$rc, lib/X $( [ "$(stat -c %Y.%y lib/X)" == "$t0" ] && echo kept || echo remade)"

# --- two-step suffix rules
rules() { printf '.SUFFIXES: .l .c .o\n.l.c:\n\tcp $< $@\n.c.o:\n\tcp $< $@\nall: lexer.o\n'; }
vsetup() {
    local c=$1 r=$d/vp/$1
    rm -rf "$r"; mkdir -p "$r"; cd "$r"
    case $c in
    absvpath) mkdir src b; echo l > src/lexer.l; { echo "VPATH = $r/src"; rules; } > b/Makefile; cd b; args= ;;
    vpathdir) mkdir src b; echo l > src/lexer.l; { echo "vpath %.l $r/src"; rules; } > b/Makefile; cd b; args= ;;
    fvpath)   mkdir src build; echo l > src/lexer.l; { echo "VPATH = src"; rules; } > build/Makefile; args="-f build/Makefile" ;;
    fcwd)     mkdir build; echo l > lexer.l; rules > build/Makefile; args="-f build/Makefile" ;;
    relvpath) mkdir src; echo l > src/lexer.l; { echo "VPATH = src"; rules; } > Makefile; args= ;;
    esac
}
for c in absvpath vpathdir fvpath fcwd relvpath; do
    vsetup $c; make $args >/dev/null 2>&1 && [ -f lexer.o ] || { failed "suffix $c: GNU make"; continue; }
    for j in -j1 -j8; do
        vsetup $c; timeout 60 $SMAK $j $args > log 2>&1; rc=$?
        [ $rc = 0 ] && [ -f lexer.o ] && pass "suffix $c $j" || failed "suffix $c $j: rc=$rc $(tail -2 log | tr '\n' '|')"
    done
done

exit $fail
