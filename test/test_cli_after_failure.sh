#!/bin/bash
# Regression: a failed build in a persistent smak (-cli, one job-master for
# many builds) stopped every later build too. The job-master's
# $stop_requested was set by the failure and never cleared, so `build good`
# after `build bad` "failed" at once without running anything.
#   - after a failure, the next build runs (and succeeds)
#   - and a failure after that is still reported
# Found 2026-12-08 while making -k / "No rule to make target" work under -j.
set -u
SMAK=${SMAK:-$(cd "$(dirname "$0")/.." && pwd)/smak}
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT; cd "$d"
unset USR_SMAK_OPT
export SMAK_RCFILE=/dev/null SMAK_CACHE_DIR=off
fail=0

printf 'bad:\n\t@echo bad; exit 1\ngood:\n\t@echo good-ran\n' > Makefile
out=$(printf 'build bad\nbuild good\nbuild bad\nbuild good\nquit\n' \
      | timeout 120 "$SMAK" -cli -j2 2>&1 | tr -d '\r')

n_good=$(grep -c 'Build succeeded: good' <<<"$out")
n_ran=$(grep -c '^good-ran' <<<"$out")
n_bad=$(grep -c 'Build failed: bad' <<<"$out")
if [ "$n_good" = 2 ] && [ "$n_ran" = 2 ] && [ "$n_bad" = 2 ]; then
    echo "PASS: builds after a failure run"
else
    echo "FAIL: builds after a failure run (succeeded=$n_good ran=$n_ran failed=$n_bad, want 2 2 2)"
    grep -a 'Build \|good-ran\|Error' <<<"$out" | sed 's/^/  /'
    fail=1
fi
exit $fail
