#!/bin/bash
# Source file properties (2026-12-13): set_source_files_properties,
# set_property(SOURCE), get_source_file_property, get_property(SOURCE),
# with DIRECTORY/TARGET_DIRECTORY scoping, as cmake 3.31 does them, and
# what a compile makes of them: COMPILE_DEFINITIONS, COMPILE_OPTIONS,
# COMPILE_FLAGS, INCLUDE_DIRECTORIES, LANGUAGE, HEADER_FILE_ONLY,
# OBJECT_DEPENDS.  Built twice: configured by smak's interpreter, and by
# real cmake (smak read only flags.make there: the same project failed,
# a.c without its definitions and include directory).
set -u
SMAK=${SMAK:-$(cd "$(dirname "$0")/.." && pwd)/smak}
command -v cc >/dev/null && command -v c++ >/dev/null || { echo "SKIP: no C/C++ compiler"; exit 77; }
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT; cd "$d"
unset USR_SMAK_OPT
fail=0

# the project: each source fails to compile (#error) or app returns 1
# where a property is not applied as cmake applies it
d=src; mkdir -p "$d/inc" "$d/sub"
cat > "$d/CMakeLists.txt" <<'EOF'
cmake_minimum_required(VERSION 3.20)
project(sfp C CXX)
add_executable(app main.c a.c b.c h.c dep.c c.c)
target_compile_definitions(app PRIVATE TGT=1)
set_source_files_properties(a.c PROPERTIES
  COMPILE_DEFINITIONS "SRC_A=1;SRC_S=\"x y\""
  COMPILE_OPTIONS "-Wall;-DOPT_A=3"
  INCLUDE_DIRECTORIES "${CMAKE_CURRENT_SOURCE_DIR}/inc"
  COMPILE_FLAGS "-DFLAG_A=4")
set_property(SOURCE a.c APPEND PROPERTY COMPILE_DEFINITIONS SRC_APP=2)
set_source_files_properties(b.c PROPERTIES LANGUAGE CXX)
set_source_files_properties(h.c PROPERTIES HEADER_FILE_ONLY TRUE)
set_source_files_properties(dep.c PROPERTIES OBJECT_DEPENDS ${CMAKE_CURRENT_SOURCE_DIR}/extra.txt)
add_subdirectory(sub)
get_source_file_property(v a.c COMPILE_DEFINITIONS)
if(NOT v STREQUAL "SRC_A=1;SRC_S=\"x y\";SRC_APP=2")
  message(FATAL_ERROR "get_source_file_property: [${v}]")
endif()
get_source_file_property(nf a.c NOPE)
get_property(s1 SOURCE a.c PROPERTY COMPILE_FLAGS SET)
get_property(s0 SOURCE a.c PROPERTY NOPE SET)
get_property(cv SOURCE c.c PROPERTY COMPILE_DEFINITIONS)
if(NOT nf STREQUAL "NOTFOUND" OR NOT s1 OR s0 OR NOT cv STREQUAL "FROM_SUB=1")
  message(FATAL_ERROR "getters: nf=${nf} s1=${s1} s0=${s0} cv=${cv}")
endif()
EOF
cat > "$d/sub/CMakeLists.txt" <<'EOF'
# sub's own property of ../c.c is not app's; TARGET_DIRECTORY app is
set_source_files_properties(../c.c PROPERTIES COMPILE_DEFINITIONS WRONG=1)
set_source_files_properties(../c.c TARGET_DIRECTORY app PROPERTIES COMPILE_DEFINITIONS FROM_SUB=1)
get_source_file_property(w ../c.c COMPILE_DEFINITIONS)
get_source_file_property(w2 ../c.c TARGET_DIRECTORY app COMPILE_DEFINITIONS)
if(NOT w STREQUAL "WRONG=1" OR NOT w2 STREQUAL "FROM_SUB=1")
  message(FATAL_ERROR "sub: w=${w} w2=${w2}")
endif()
EOF
echo '#define INC_OK 1' > "$d/inc/only_in_inc.h"
cat > "$d/a.c" <<'EOF'
#include "only_in_inc.h"
#include <string.h>
#if !defined(SRC_A) || SRC_A != 1 || !defined(TGT) || SRC_APP != 2 || OPT_A != 3 || FLAG_A != 4 || !INC_OK
#error a.c: the source properties are missing
#endif
int a(void) { return strcmp(SRC_S, "x y") == 0; }
EOF
echo 'extern "C" int b(void) { return __cplusplus > 0; }' > "$d/b.c"
echo '#error a HEADER_FILE_ONLY source was compiled' > "$d/h.c"
echo 'int dep(void) { return 1; }' > "$d/dep.c"
printf '#if !defined(FROM_SUB) || defined(WRONG)\n#error c.c: the directory scoping is wrong\n#endif\nint c(void) { return 1; }\n' > "$d/c.c"
echo 'int a(void), b(void), dep(void), c(void); int main(void) { return a() && b() && dep() && c() ? 0 : 1; }' > "$d/main.c"
: > "$d/extra.txt"

# build in $1 (configured) with smak; then the OBJECT_DEPENDS file newer:
# its object made again, no other
build_and_check() {
    local b=$1 what=$2 out rc a0 d0
    out=$(cd "$b" && timeout 300 $SMAK app 2>&1); rc=$?
    if [ $rc -eq 0 ] && "$b/app"; then
        echo "PASS: $what: built, every source property applied"
    else
        echo "FAIL: $what: build rc=$rc"; echo "$out" | grep -E 'error|Error' | head -5; fail=1; return
    fi
    a0=$(stat -c %y "$b/CMakeFiles/app.dir/a.c.o"); d0=$(stat -c %y "$b/CMakeFiles/app.dir/dep.c.o")
    touch -d "@$(( $(date +%s) + 5 ))" src/extra.txt
    out=$(cd "$b" && timeout 300 $SMAK app 2>&1); rc=$?
    if [ $rc -eq 0 ] && [ "$(stat -c %y "$b/CMakeFiles/app.dir/dep.c.o")" != "$d0" ] &&
       [ "$(stat -c %y "$b/CMakeFiles/app.dir/a.c.o")" = "$a0" ]; then
        echo "PASS: $what: OBJECT_DEPENDS makes its object again, no other"
    else
        echo "FAIL: $what: OBJECT_DEPENDS (rc=$rc)"; fail=1
    fi
}

mkdir ib
(cd ib && $SMAK -cmake-interp-only -S ../src -B . > ../interp.log 2>&1); rc=$?
if [ $rc -eq 0 ] && ! grep -q 'CMake Error' interp.log; then
    echo "PASS: configure (the getters, DIRECTORY/TARGET_DIRECTORY scoping)"
    build_and_check ib "smak's interpreter"
else
    echo "FAIL: configure (rc=$rc)"; grep -E 'CMake Error|nknown' interp.log | head -5; fail=1
fi

if command -v cmake >/dev/null; then
    if cmake -G "Unix Makefiles" -S src -B rb > cmake.log 2>&1; then
        build_and_check rb "real cmake, built by smak"
    else
        echo "FAIL: real cmake configure"; tail -5 cmake.log; fail=1
    fi
else
    echo "SKIP: cmake not installed (real-cmake tree)"
fi
exit $fail
