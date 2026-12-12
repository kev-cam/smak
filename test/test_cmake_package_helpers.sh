#!/bin/bash
# Regression (Xyce, 2026-12-12): what a fresh `smak -cmake` of Xyce stopped on
#   - write_basic_package_version_file(COMPATIBILITY AnyNewerVersion) and
#     include(CPack) found no template: CMAKE_ROOT was not set
#   - configure_package_config_file without INSTALL_PREFIX: "INSTALL_PREFIX
#     must be an absolute path"; cmake_parse_arguments defined keywords that
#     were not given (as ''), cmake leaves them undefined
#   - targets by name (`smak core`, `smak core/fast`), as cmake's Makefile has
# and, with real cmake driving smak as its make program, try_compile's
# scratch project (`smak -f Makefile cmTC_*/fast`, then `-f .../build.make`)
set -u
SMAK=${SMAK:-$(cd "$(dirname "$0")/.." && pwd)/smak}
command -v cc >/dev/null || { echo "SKIP: no C compiler"; exit 77; }
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT; cd "$d"
unset USR_SMAK_OPT

mkdir src
cat > src/CMakeLists.txt <<'EOF'
cmake_minimum_required(VERSION 3.20)
project(pkg VERSION 1.2.3 LANGUAGES C)
include(CMakePackageConfigHelpers)
function(probe)
  cmake_parse_arguments(P "FLAG;OTHER" "ONE;TWO" "MANY" ${ARGN})
  if(NOT P_FLAG OR P_OTHER OR NOT "${P_OTHER}" STREQUAL "FALSE")
    message(FATAL_ERROR "options: FLAG=${P_FLAG} OTHER=${P_OTHER}")
  endif()
  if(NOT P_ONE STREQUAL "a" OR DEFINED P_TWO OR DEFINED P_MANY)
    message(FATAL_ERROR "keywords not given must be undefined")
  endif()
  if(DEFINED P_UNPARSED_ARGUMENTS OR DEFINED P_KEYWORDS_MISSING_VALUES)
    message(FATAL_ERROR "empty UNPARSED/KEYWORDS_MISSING_VALUES must be undefined")
  endif()
endfunction()
probe(FLAG ONE a)
write_basic_package_version_file(${CMAKE_BINARY_DIR}/pkgConfigVersion.cmake
  VERSION ${PROJECT_VERSION} COMPATIBILITY AnyNewerVersion)
file(WRITE ${CMAKE_BINARY_DIR}/pkgConfig.cmake.in "@PACKAGE_INIT@\nset(PKG_OK 1)\n")
configure_package_config_file(${CMAKE_BINARY_DIR}/pkgConfig.cmake.in
  ${CMAKE_BINARY_DIR}/pkgConfig.cmake INSTALL_DESTINATION lib/cmake/pkg)
add_library(core STATIC core.c)
add_executable(app main.c)
target_link_libraries(app core)
set(CPACK_PACKAGE_NAME pkg)
include(CPack)
EOF
printf 'int core(void) { return 42; }\n' > src/core.c
printf 'int core(void);\nint main(void) { return core() == 42 ? 0 : 1; }\n' > src/main.c

fail=0
mkdir build
(cd build && $SMAK -cmake-interp-only -S ../src -B . > ../interp.log 2>&1); rc=$?
if [ $rc -eq 0 ] && ! grep -q 'CMake Error' interp.log; then
    echo "PASS: configure (package helpers, CPack, cmake_parse_arguments)"
else
    echo "FAIL: configure (rc=$rc)"; grep -E 'CMake Error|configure errors' interp.log; fail=1
fi
if grep -q 'PACKAGE_VERSION "1.2.3"' build/pkgConfigVersion.cmake 2>/dev/null &&
   grep -q 'PACKAGE_VERSION VERSION_LESS PACKAGE_FIND_VERSION' build/pkgConfigVersion.cmake &&
   grep -q 'set(PKG_OK 1)' build/pkgConfig.cmake 2>/dev/null && [ -f build/CPackConfig.cmake ]; then
    echo "PASS: AnyNewerVersion file, package config file, CPackConfig.cmake"
else
    echo "FAIL: generated files"; ls build; fail=1
fi
out=$(cd build && timeout 120 $SMAK core/fast 2>&1); rc=$?
if [ $rc -eq 0 ] && [ -f build/libcore.a ] && [ ! -e build/app ]; then
    echo "PASS: smak core/fast"
else
    echo "FAIL: smak core/fast (rc=$rc)"; echo "$out" | tail -3; fail=1
fi
out=$(cd build && timeout 120 $SMAK app 2>&1); rc=$?
if [ $rc -eq 0 ] && build/app; then
    echo "PASS: smak app"
else
    echo "FAIL: smak app (rc=$rc)"; echo "$out" | tail -3; fail=1
fi

# real cmake with smak as its make program: try_compile's scratch projects
if command -v cmake >/dev/null; then
    mkdir tc
    cat > tc/CMakeLists.txt <<'EOF'
cmake_minimum_required(VERSION 3.20)
project(tc C)
include(CheckIncludeFile)
check_include_file(stdio.h HAVE_STDIO_H)
if(NOT HAVE_STDIO_H)
  message(FATAL_ERROR "try_compile failed")
endif()
EOF
    if SMAK_CMAKE_REAL=1 cmake -G "Unix Makefiles" -DCMAKE_MAKE_PROGRAM="$SMAK" -S tc -B tcb > tc.log 2>&1 &&
       grep -q 'HAVE_STDIO_H:INTERNAL=1' tcb/CMakeCache.txt; then
        echo "PASS: cmake's try_compile with smak as make program"
    else
        echo "FAIL: cmake's try_compile with smak as make program"; grep -E 'No rule|Error' tc.log | head -5; fail=1
    fi
else
    echo "SKIP: cmake not installed (try_compile check)"
fi
exit $fail
