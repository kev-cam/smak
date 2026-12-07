#!/bin/bash
# Regression: smak's CMakeLists interpreter on Elmer FEM 26.2 (2026-12-07), which
# configured "successfully" with nothing to build:
#   - return() in a find module (Elmer's FindMKL.cmake without MKL) or a
#     package config file ended the calling CMakeLists.txt too
#   - message(FATAL_ERROR) and find_package(... REQUIRED) not found did not
#     fail the configure, so smak -cmake exited 0 and never fell back to cmake
#   - the stub Makefile's all/install exited 0 under GNU make
set -u
SMAK=${SMAK:-$(cd "$(dirname "$0")/.." && pwd)/smak}
command -v cc >/dev/null || { echo "SKIP: no C compiler"; exit 77; }
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT; cd "$d"
unset USR_SMAK_OPT
fail=0
interp() {   # interp <src> <build>: run the interpreter alone, return its exit status
    rm -rf "$2"; mkdir -p "$2"
    (cd "$2" && $SMAK -cmake-interp-only -S "$d/$1" -B . > interp.log 2>&1)
}

# return() in a find module and in a package config file
mkdir -p ret/cmake ret/pkg
cat > ret/CMakeLists.txt <<'EOF'
cmake_minimum_required(VERSION 3.10)
project(ret C)
list(APPEND CMAKE_MODULE_PATH ${CMAKE_SOURCE_DIR}/cmake)
find_package(Early)
set(Late_DIR ${CMAKE_SOURCE_DIR}/pkg)
find_package(Late CONFIG)
add_executable(after main.c)
EOF
printf 'set(Early_FOUND FALSE)\nreturn()\nset(Early_FOUND TRUE)\n' > ret/cmake/FindEarly.cmake
printf 'set(Late_FOUND TRUE)\nreturn()\nset(Late_FOUND FALSE)\n' > ret/pkg/LateConfig.cmake
printf 'int main(void) { return 0; }\n' > ret/main.c
if interp ret b1 && [ -d b1/CMakeFiles/after.dir ]; then
    echo "PASS: return() in a find module / config file ends only that file"
else
    echo "FAIL: return() in a find module / config file"; tail -5 b1/interp.log; fail=1
fi

# configure errors fail the configure; a clean project still succeeds
for kind in fatal send required; do
    mkdir -p err_$kind
    printf 'int main(void) { return 0; }\n' > err_$kind/main.c
    case $kind in
        fatal)    line='message(FATAL_ERROR "no way")' ;;
        send)     line='message(SEND_ERROR "bad")' ;;
        required) line='find_package(NoSuchPackageAnywhere REQUIRED)' ;;
    esac
    printf 'cmake_minimum_required(VERSION 3.10)\nproject(e C)\n%s\nadd_executable(app main.c)\n' "$line" > err_$kind/CMakeLists.txt
    if ! interp err_$kind b_$kind && grep -q 'configure errors: 1' b_$kind/interp.log; then
        echo "PASS: $kind error fails the configure"
    else
        echo "FAIL: $kind error did not fail the configure"; tail -5 b_$kind/interp.log; fail=1
    fi
done
if interp ret b_ok && ! grep -q 'configure errors' b_ok/interp.log; then
    echo "PASS: a clean project configures with exit 0"
else
    echo "FAIL: clean project"; tail -5 b_ok/interp.log; fail=1
fi

# numeric if() comparisons are false unless both sides are numbers
# (Elmer: if(RUN_RETURN_VALUE EQUAL 0) after an unimplemented try_run)
mkdir -p num
cat > num/CMakeLists.txt <<'EOF'
cmake_minimum_required(VERSION 3.10)
project(num C)
if(NEVER_SET_VAR EQUAL 0)
  add_executable(bad_unset main.c)
endif()
set(word abc)
if(word LESS 5)
  add_executable(bad_word main.c)
endif()
if(12 GREATER 3 AND 2.5 LESS_EQUAL 2.5 AND -1 LESS 0)
  add_executable(good_num main.c)
endif()
EOF
printf 'int main(void) { return 0; }\n' > num/main.c
if interp num bn && [ -d bn/CMakeFiles/good_num.dir ] && [ ! -d bn/CMakeFiles/bad_unset.dir ] && [ ! -d bn/CMakeFiles/bad_word.dir ] \
   && ! grep -q "isn't numeric" bn/interp.log; then
    echo "PASS: numeric comparisons need numbers on both sides"
else
    echo "FAIL: numeric comparisons"; ls bn/CMakeFiles; tail -3 bn/interp.log; fail=1
fi

# the stub Makefile must not pretend to build under GNU make
if [ -x /usr/bin/make ]; then
    mkdir -p plain
    printf 'cmake_minimum_required(VERSION 3.10)\nproject(p C)\nadd_executable(app main.c)\ninstall(TARGETS app DESTINATION bin)\n' > plain/CMakeLists.txt
    printf 'int main(void) { return 0; }\n' > plain/main.c
    if interp plain bp && [ -f bp/Makefile ] && [ -f bp/install.sh ] \
       && ! /usr/bin/make -C bp >/dev/null 2>&1 && ! /usr/bin/make -C bp install >/dev/null 2>&1 && [ ! -e bp/install ]; then
        echo "PASS: GNU make on the stub Makefile fails (all, install)"
    else
        echo "FAIL: GNU make on the stub Makefile"; ls bp; fail=1
    fi
fi
exit $fail
