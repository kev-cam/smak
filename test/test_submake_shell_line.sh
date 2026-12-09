#!/bin/bash
# Regression: recipe lines that run $(MAKE), compared with GNU make, in
# sequential mode and under -j (docs/bugs.md, found 2026-12-01 reviewing
# xpra-tools b90ade4):
#   - `$(MAKE) -C sub fail || { ...; }` was taken for a plain sub-make with
#     goal `fail || { ...; }`: nothing ran and the build succeeded
#     (is_recursive_make, execute_command_sequential).
#   - under -j, after `true && $(MAKE) -C sub fail` failed, the next line ran:
#     is_builtin_command called the line a builtin (first word `true`), so the
#     later lines ran in the parent at once.
#   - `$(MAKE) -C sub show P=/p/review-make-x/q`: "make" in the value became
#     "smak"; under -j the variable arrived empty.
set -u
SMAK=${SMAK:-$(cd "$(dirname "$0")/.." && pwd)/smak}
command -v make >/dev/null || { echo "SKIP: GNU make not installed"; exit 77; }
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT; cd "$d"
unset USR_SMAK_OPT MAKEFLAGS
fail=0
mkdir sub
cat > sub/Makefile <<'EOF'
fail:
	@touch ../ran; exit 1
slowfail:
	@sleep 1; touch ../ran; exit 1
good:
	@touch ../ran; echo GOOD
show:
	@echo "P=[$(P)] Q=[$(Q)]"
EOF

# check NAME: the top Makefile is in ./Makefile; compares output lines that
# smak and make both print on stdout (no make[1] chatter), status (0 or not)
# and whether the sub-make ran.
check() {
    local name=$1 modes=${2:-"seq -j4"} want wantrc wantran got gotrc gotran j
    rm -f ran; want=$(make --no-print-directory -s Q=c 2>/dev/null); wantrc=$?
    [ $wantrc = 0 ] || wantrc=1; wantran=$([ -e ran ] && echo y || echo n)
    for j in $modes; do
        [ $j = seq ] && j=
        rm -f ran
        timeout 60 $SMAK -s $j Q=c > out 2>/dev/null; gotrc=$?
        got=$(grep -v '^Task\|^Job\|smak\(\[[0-9]*\]\)\?: \*\*\*' out)
        [ $gotrc = 0 ] || [ $gotrc = 124 ] || gotrc=1
        gotran=$([ -e ran ] && echo y || echo n)
        if [ "$got" == "$want" ] && [ $gotrc = $wantrc ] && [ $gotran = $wantran ]; then
            echo "PASS: $name ${j:-seq}"
        else
            echo "FAIL: $name ${j:-seq}"
            echo "  make: status $wantrc, ran $wantran, output '$want'"
            echo "  smak: status $gotrc, ran $gotran, output '$got'"
            fail=1
        fi
    done
}

printf 'all:\n\t@$(MAKE) -C sub fail || { echo "(failed)"; exit 1; }\n\t@echo NEXT\n' > Makefile
check 'make line || { ...; } (failing)'
printf 'all:\n\t@$(MAKE) -C sub good || { echo "(failed)"; exit 1; }\n\t@echo NEXT\n' > Makefile
check 'make line || { ...; } (succeeding)'
# (smak's own failure status is not make's 2: only failed or not is compared.
# Sequential only: under -j a failed job of a sub-make started by the shell
# stops the whole build although the shell goes on (bugs.md, open).)
printf 'all:\n\t@$(MAKE) -C sub fail; [ $$? = 0 ] && echo ok || echo failed\n\t@echo NEXT\n' > Makefile
check 'make line; echo' seq
printf 'all:\n\t@true && $(MAKE) -C sub fail\n\t@echo NEXT\n' > Makefile
check 'true && make line (failing)'
printf 'all:\n\t@true && $(MAKE) -C sub good\n\t@echo NEXT\n' > Makefile
check 'true && make line (succeeding)'
printf 'all:\n\t@if true; then $(MAKE) -C sub slowfail; fi\n\t@echo NEXT\n' > Makefile
check 'if ...; then make line; fi (failing)'
printf 'P = /p/review-make-x/q\nall:\n\t@$(MAKE) -C sub show P=$(P)\n' > Makefile
check 'variable on the make line'
printf 'all:\n\t@$(MAKE) -C sub P=only\n' > Makefile
check 'variable and no goal on the make line'

exit $fail
