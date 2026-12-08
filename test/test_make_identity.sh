#!/bin/bash
# Regression, compared with GNU make; scripts that look for GNU make and
# makefiles that use target-specific exports (Verilator's test driver and
# its t_ccache_report):
#   - `smak --version` names the GNU make version smak follows ("make X.Y"),
#     and $(MAKE_VERSION), $(MAKE_HOST), $(.FEATURES), $(.VARIABLES) are set.
#   - `target: export VAR = v` exports VAR to that target's recipe (and its
#     prerequisites' and sub-makes'); a target-specific value of an
#     exported or environment variable reaches the recipe's environment.
#   - `target: override VAR = v` beats a command-line VAR; without
#     `override` the command line wins. `target: VAR != cmd` runs cmd.
set -u
SMAK=${SMAK:-$(cd "$(dirname "$0")/.." && pwd)/smak}
command -v make >/dev/null || { echo "SKIP: GNU make not installed"; exit 77; }
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT; cd "$d"
unset USR_SMAK_OPT MAKEFLAGS
export SMAK_CACHE_DIR=off
fail=0
pass() { echo "PASS: $*"; }
failed() { echo "FAIL: $*"; fail=1; }
check() { # name [make args]  (makefile on stdin)
    local name=$1; shift
    local dir; dir=$(mktemp -d "$d/t.XXXX"); cat > "$dir/Makefile"
    local want; want=$(cd "$dir" && make -s "$@" 2>&1 | sort)
    for j in "" -j1 -j4; do
        local got; got=$(cd "$dir" && timeout 60 $SMAK -s $j "$@" 2>&1 | sort)
        [ "$got" == "$want" ] && pass "$name ${j:-seq}" || failed "$name ${j:-seq}: make '$want', smak '$got'"
    done
}

# --- version
v=$($SMAK --version | head -1)
[[ $v =~ [Mm]ake\ ([0-9]+\.[0-9]+) ]] && pass "--version names a make version ($v)" || failed "--version: '$v'"
[[ $v == GNU\ Make* ]] && pass "--version says GNU Make" || failed "--version: '$v'"
check "MAKE_VERSION is set" <<'EOF'
all: ; @echo $(if $(MAKE_VERSION),yes,no) $(if $(MAKE_HOST),yes,no)
EOF
check ".FEATURES lists else-if and target-specific" <<'EOF'
all: ; @echo $(filter else-if target-specific,$(.FEATURES))
EOF
check ".VARIABLES lists makefile variables" <<'EOF'
MINE = 1
all: ; @echo $(sort $(filter MINE CURDIR,$(.VARIABLES)))
EOF

# --- target-specific export
check "target: export VAR" <<'EOF'
all: export V=t
all: ; @echo "[$$V]"
EOF
check "target value of an exported variable" <<'EOF'
V=g
export V
all: V=t
all: ; @echo "[$$V]"
EOF
check "target value of an environment variable" <<'EOF'
HOME=/x
all: HOME=/t
all: ; @echo "[$$HOME]"
EOF
check "pattern: export VAR" <<'EOF'
%.x: export V=p
all: a.x
a.x: ; @echo "[$$V]"
EOF
check "target export reaches prerequisites" <<'EOF'
all: export V=t
all: dep ; @echo "all [$$V]"
dep: ; @echo "dep [$$V]"
EOF
check "target export reaches a sub-make" <<'EOF'
all: export V=t
all: ; @$(MAKE) -s sub
sub: ; @echo "sub [$$V]"
EOF
check "target export reaches a sub-make with -C" <<'EOF'
all: export V=t
all: ; @mkdir -p d; printf 'x:;@echo "d [$$$$V]"\n' > d/Makefile; $(MAKE) -s -C d
EOF
check "target: override VAR beats the command line" V=cmd <<'EOF'
all: override V=t
all: ; @echo "[$(V)]"
EOF
check "the command line beats target: VAR" V=cmd <<'EOF'
all: V=t
all: ; @echo "[$(V)]"
EOF
check "target: VAR != cmd" <<'EOF'
all: V != echo hi
all: ; @echo "[$(V)]"
EOF
exit $fail
