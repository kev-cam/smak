#!/bin/bash
# <name>/fast (2026-12-13): builds the target alone, as cmake's
# `$(MAKE) -f CMakeFiles/<name>.dir/build.make CMakeFiles/<name>.dir/build`
# does: its objects, then the link if the output is missing or older than an
# object or a linked target's output.  The targets it links are not made: a
# missing one stops it ("No rule to make target").  smak used to build them.
# Run on a tree configured by smak's interpreter and one by real cmake (whose
# DependInfo also names the link's depfile, "" "app" "gcc" ".../link.d", which
# smak took for an object: the output a prerequisite of itself).
set -u
SMAK=${SMAK:-$(cd "$(dirname "$0")/.." && pwd)/smak}
command -v cc >/dev/null || { echo "SKIP: no C compiler"; exit 77; }
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT; cd "$d"
unset USR_SMAK_OPT
fail=0
mkdir src
cat > src/CMakeLists.txt <<'CM'
cmake_minimum_required(VERSION 3.20)
project(fastp C)
add_library(base STATIC base.c)
add_library(mid SHARED mid.c)
target_link_libraries(mid PRIVATE base)
add_executable(app main.c)
target_link_libraries(app PRIVATE mid)
CM
echo 'int base(void){return 1;}' > src/base.c
echo 'int base(void); int mid(void){return base()+1;}' > src/mid.c
echo 'int mid(void); int main(void){return mid()==2?0:1;}' > src/main.c

ok()  { echo "PASS: $1"; }
bad() { echo "FAIL: $1"; fail=1; }

check() {   # $1 = build dir, $2 = label
    local b=$1 L=$2 out rc
    out=$(cd "$b" && $SMAK mid/fast 2>&1); rc=$?
    if [ $rc -ne 0 ] && grep -q "No rule to make target 'libbase.a', needed by 'libmid.so'" <<<"$out" \
       && [ ! -e "$b/libbase.a" ] && [ ! -e "$b/libmid.so" ]; then
        ok "$L: mid/fast does not make base, stops without it"
    else bad "$L: mid/fast without libbase.a (rc=$rc)"; echo "$out" | tail -3; fi
    (cd "$b" && $SMAK base/fast >/dev/null 2>&1)
    out=$(cd "$b" && $SMAK mid/fast 2>&1); rc=$?
    [ $rc -eq 0 ] && [ -e "$b/libmid.so" ] && ok "$L: mid/fast links" || { bad "$L: mid/fast link (rc=$rc)"; echo "$out" | tail -3; }
    find src "$b" -type f -exec touch -d "2 hours ago" {} +; touch "$b/libmid.so"
    out=$(cd "$b" && $SMAK mid/fast 2>&1)
    grep -q -- '-o libmid.so' <<<"$out" && bad "$L: up-to-date mid/fast relinked" || ok "$L: up-to-date mid/fast does nothing"
    touch "$b/libbase.a"
    out=$(cd "$b" && $SMAK mid/fast 2>&1)
    grep -q -- '-o libmid.so' <<<"$out" && ok "$L: newer libbase.a relinks" || bad "$L: newer libbase.a did not relink"
    out=$(cd "$b" && $SMAK -j2 app/fast 2>&1); rc=$?
    [ $rc -eq 0 ] && [ -x "$b/app" ] && ! grep -q 'mid.c' <<<"$out" \
        && ok "$L: -j2 app/fast builds app alone" || { bad "$L: -j2 app/fast (rc=$rc)"; echo "$out" | tail -3; }
    rm -f "$b/app" "$b/libmid.so" "$b/libbase.a"
    out=$(cd "$b" && $SMAK app 2>&1); rc=$?
    [ $rc -eq 0 ] && [ -x "$b/app" ] && (cd "$b" && LD_LIBRARY_PATH=. ./app) \
        && ok "$L: app (no /fast) makes what it links" || { bad "$L: app (rc=$rc)"; echo "$out" | tail -3; }
}

mkdir ib
if (cd ib && $SMAK -cmake-interp-only -S ../src -B . > ../interp.log 2>&1); then
    check ib "smak's interpreter"
else bad "interpreter configure"; tail -5 interp.log; fi

CMAKE=
for c in $(type -ap cmake); do
    "$c" --version 2>/dev/null | grep -q '^cmake version' && ! grep -q smak "$(readlink -f "$c")" 2>/dev/null && { CMAKE=$c; break; }
done
if [ -n "$CMAKE" ]; then
    if "$CMAKE" -G "Unix Makefiles" -S src -B rb > cmake.log 2>&1; then
        check rb "real cmake"
    else bad "real cmake configure"; tail -5 cmake.log; fi
else
    echo "SKIP: real cmake not installed"
fi
exit $fail
