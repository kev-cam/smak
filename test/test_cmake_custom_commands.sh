#!/bin/bash
# Custom commands in trees configured by real cmake (2026-12-13).  smak made
# rules only for compiles and links there: an add_custom_command output had
# no rule (or, with a DEPFILE, a compile of no source), add_custom_target
# targets were unknown, so a tree cmake had not built failed and an edited
# input left its output stale.  Now build.make's own rules are used: a
# generated source and header, a DEPFILE, a $ for the shell, two outputs, a
# header made by another directory's custom target the target depends on,
# custom targets in ALL and not; sequential and -j4.
set -u
SMAK=${SMAK:-$(cd "$(dirname "$0")/.." && pwd)/smak}
command -v cc >/dev/null || { echo "SKIP: no C compiler"; exit 77; }
CMAKE=
for c in $(type -ap cmake); do
    grep -q smak "$(readlink -f "$c")" 2>/dev/null && continue
    "$c" --version 2>/dev/null | grep -q '^cmake version' && { CMAKE=$c; break; }
done
[ -n "$CMAKE" ] || { echo "SKIP: real cmake not installed"; exit 77; }
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT; cd "$d"
unset USR_SMAK_OPT
fail=0
ok()  { echo "PASS: $1"; }
bad() { echo "FAIL: $1"; fail=1; }

mkdir -p src/sub
cat > src/CMakeLists.txt <<'CM'
cmake_minimum_required(VERSION 3.20)
project(ccp C)
add_custom_command(OUTPUT gen.c
  COMMAND sh ${CMAKE_CURRENT_SOURCE_DIR}/gen.sh ${CMAKE_CURRENT_SOURCE_DIR}/gen.in gen.c
  DEPENDS ${CMAKE_CURRENT_SOURCE_DIR}/gen.in ${CMAKE_CURRENT_SOURCE_DIR}/gen.sh
  COMMENT "Making gen.c")
add_custom_command(OUTPUT dep.c
  COMMAND sh ${CMAKE_CURRENT_SOURCE_DIR}/gend.sh ${CMAKE_CURRENT_SOURCE_DIR} dep.c dep.c.d
  DEPENDS ${CMAKE_CURRENT_SOURCE_DIR}/gend.sh
  DEPFILE dep.c.d)
add_custom_command(OUTPUT two_a.h two_b.h
  COMMAND sh -c "n=5; echo \"#define TWO \$n\" > two_a.h; cp two_a.h two_b.h"
  VERBATIM)
add_executable(gapp gmain.c ${CMAKE_CURRENT_BINARY_DIR}/gen.c ${CMAKE_CURRENT_BINARY_DIR}/dep.c ${CMAKE_CURRENT_BINARY_DIR}/two_b.h)
target_include_directories(gapp PRIVATE ${CMAKE_CURRENT_BINARY_DIR} ${CMAKE_CURRENT_BINARY_DIR}/sub)
add_subdirectory(sub)
add_dependencies(gapp mkhdr)
add_custom_target(stamp ALL COMMAND ${CMAKE_COMMAND} -E touch stamp.txt)
add_custom_target(notall COMMAND ${CMAKE_COMMAND} -E touch notall.txt)
CM
cat > src/sub/CMakeLists.txt <<'CM'
add_custom_command(OUTPUT ${CMAKE_CURRENT_BINARY_DIR}/sub.h
  COMMAND sh -c "echo '#define SUBV 1' > sub.h"
  DEPENDS ${CMAKE_CURRENT_SOURCE_DIR}/sub.in VERBATIM)
add_custom_target(mkhdr DEPENDS ${CMAKE_CURRENT_BINARY_DIR}/sub.h)
CM
touch src/sub/sub.in
echo 'int gen(void){return VAL;}' > src/gen.in
printf '#!/bin/sh\n{ echo "#define VAL 7"; cat "$1"; } > "$2"\n' > src/gen.sh
printf '#!/bin/sh\necho "int dep(void){return $(cat $1/dep.inc);}" > "$2"; echo "$2: $1/dep.inc" > "$3"\n' > src/gend.sh
echo 3 > src/dep.inc
# 0 when gen 7 + dep (dep.inc) + TWO 5 + SUBV 1 is 16
printf '#include "two_b.h"\n#include "sub.h"\nint gen(void); int dep(void); int main(void){return gen()+dep()+TWO+SUBV==16?0:1;}\n' > src/gmain.c

old() { find src "$1" -type f -exec touch -d '2 hours ago' {} +; }

for J in "" -j4; do
    L="smak${J:+ $J}"
    rm -rf b
    "$CMAKE" -G "Unix Makefiles" -S src -B b > cmake.log 2>&1 || { bad "cmake configure"; tail -5 cmake.log; break; }
    out=$(cd b && timeout 300 $SMAK $J 2>&1); rc=$?
    if [ $rc -eq 0 ] && (cd b && ./gapp); then ok "$L: from scratch (generated source, header, other dir's header)"
    else bad "$L: from scratch (rc=$rc)"; echo "$out" | tail -5; fi
    grep -q 'Deadlock\|ASSERTION' <<<"$out" && bad "$L: $(grep -m1 'Deadlock\|ASSERTION' <<<"$out")"
    [ -e b/stamp.txt ] && ok "$L: custom target in ALL ran" || bad "$L: custom target in ALL did not run"
    [ ! -e b/notall.txt ] && ok "$L: custom target not in ALL left out" || bad "$L: custom target not in ALL ran"
    grep -q 'Making gen.c' <<<"$out" && ok "$L: COMMENT shown" || bad "$L: no COMMENT"

    old b
    out=$(cd b && timeout 120 $SMAK $J 2>&1)
    grep -qE 'Making|Generating|-o gapp' <<<"$out" && { bad "$L: up to date tree rebuilt"; echo "$out" | tail -5; } || ok "$L: up to date: nothing generated or relinked"

    echo 4 > src/dep.inc
    out=$(cd b && timeout 120 $SMAK $J 2>&1)
    if grep -q 'Generating dep.c' <<<"$out" && ! (cd b && ./gapp); then ok "$L: an input only the DEPFILE names regenerates"
    else bad "$L: DEPFILE input"; echo "$out" | tail -5; fi
    echo 3 > src/dep.inc

    old b; touch src/gen.in
    out=$(cd b && timeout 120 $SMAK $J 2>&1)
    if grep -q 'Making gen.c' <<<"$out" && ! grep -q 'Generating dep.c' <<<"$out" && grep -q -- '-o gapp' <<<"$out"
    then ok "$L: edited DEPENDS input regenerates only its output, relinks"
    else bad "$L: edited DEPENDS input"; echo "$out" | tail -5; fi

    out=$(cd b && timeout 120 $SMAK $J notall 2>&1)
    [ -e b/notall.txt ] && ok "$L: custom target by name" || { bad "$L: smak notall"; echo "$out" | tail -3; }

    (cd b && timeout 120 $SMAK clean >/dev/null 2>&1)
    [ ! -e b/gen.c ] && [ ! -e b/sub/sub.h ] && ok "$L: clean removes generated files" || bad "$L: clean left generated files"
done
exit $fail
