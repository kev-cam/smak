#!/bin/bash
# Regression: order-only prerequisites of a sub-make's targets under -j.
# nvc's Makefile analyses its VHDL libraries with the compiler it has just
# linked:
#     lib/std/STD.STANDARD: $(srcdir)/lib/std/standard.vhd | $(DRIVER)
#             $(nvc) --work=lib/std -a ...
#     everything: ...
#             $(MAKE) $(AM_MAKEFLAGS) all-am $(check_PROGRAMS)
# A sub-make that relays its jobs to the job-master sent each job's normal
# prerequisites and nothing of what stands after the `|`, so the library
# jobs were dispatched at once: "Cannot exec './bin/nvc': No such file or
# directory", from a fresh tree, at every -j (and at -j1: the job-master
# runs the sub-make's jobs then too).  `smak all-am` itself was right.
#   - an order-only prerequisite the sub-make has to make: with and without
#     normal prerequisites beside it, named through a variable, listed after
#     the targets that need it
#   - one that exists but is out of date: it is remade before the target
#     that names it runs (GNU make remakes an order-only prerequisite, it
#     only does not make the target newer)
#   - one behind a target with no recipe, after the `|` (`| tools`,
#     `tools: bin/tool`) and before it (`out: tools`, `tools: | bin/tool`)
#   - a run after the tool's source changed remakes the tool and not the
#     outputs; the run after that does nothing
#   - one that is an intermediate file of a pattern rule; one whose waiter
#     is a recipe the job-master runs itself (`mkdir $@`); one in a
#     sub-make started with -C
#   - one whose own recipe is `$(MAKE) $@ ...` (zstd's libzstd.a): the
#     job-master queues the inner job under another name, and the jobs
#     waiting for it have to follow
#   - one that fails: the targets that name it are not made, and nothing but
#     its own error is printed
#   - a ring of prerequisites, through a `|` or not, is cut as make cuts it
#     (it left the job-master computing layers for ever)
#   - a sub-make whose target runs another `$(MAKE) goal` of the same
#     makefile: its jobs are submitted once, by the inner sub-make (twice,
#     the outer one was never told they were done, and smak never ended)
# Found building nvc from scratch (2026-12-17).  test_order_only_relay.sh
# came with the order-only fix itself (09187c3); these are the shapes of the
# reviews after it.  At 09187c3 the rings, the nested sub-makes and the
# recipe-less target in between fail.
set -u
SMAK=${SMAK:-$(cd "$(dirname "$0")/.." && pwd)/smak}
command -v make >/dev/null || { echo "SKIP: GNU make not installed"; exit 77; }
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT; cd "$d"
unset USR_SMAK_OPT
fail=0

tool_rules() {
cat <<'EOF'
bin/tool: t.o
	@mkdir -p bin; sleep 0.5; printf '#!/bin/sh\necho made\n' > bin/tool; chmod +x bin/tool
t.o:
	@touch t.o
EOF
}
mk() { mkdir -p "$1"; cat > "$1/Makefile"; tool_rules >> "$1/Makefile"; touch "$1/in.v"; }

mk plain <<'EOF'
all:
	@$(MAKE) --no-print-directory sub
sub: bin/tool out/a out/b
out/a: | bin/tool
	@mkdir -p out; ./bin/tool > $@
out/b: | bin/tool
	@mkdir -p out; ./bin/tool > $@
EOF
mk withsrc <<'EOF'
all:
	@$(MAKE) --no-print-directory sub
sub: bin/tool out/a out/b
out/a: in.v | bin/tool
	@mkdir -p out; ./bin/tool > $@
out/b: in.v | bin/tool
	@mkdir -p out; ./bin/tool > $@
EOF
mk viavar <<'EOF'
DRIVER = bin/tool
all:
	@$(MAKE) --no-print-directory sub
sub: out/a out/b $(DRIVER)
out/a: in.v | $(DRIVER)
	@mkdir -p out; ./bin/tool > $@
out/b: in.v | $(DRIVER)
	@mkdir -p out; ./bin/tool > $@
out/b: out/a
EOF
mk norecipe <<'EOF'
all:
	@$(MAKE) --no-print-directory sub
sub: out/a out/b
tools: bin/tool
out/a: in.v | tools
	@mkdir -p out; ./bin/tool > $@
out/b: in.v | tools
	@mkdir -p out; ./bin/tool > $@
.PHONY: tools
EOF
mk behind <<'EOF'
all:
	@$(MAKE) --no-print-directory sub
sub: out/a out/b
tools: | bin/tool
out/a: in.v tools
	@mkdir -p out; ./bin/tool > $@
out/b: in.v tools
	@mkdir -p out; ./bin/tool > $@
.PHONY: tools
EOF
mk nested <<'EOF'
all:
	@$(MAKE) --no-print-directory l1
l1:
	@$(MAKE) --no-print-directory l2
l2: out/a out/b
out/a: in.v | bin/tool
	@mkdir -p out; ./bin/tool > $@
out/b: in.v | bin/tool
	@mkdir -p out; ./bin/tool > $@
EOF

# what a tree holds after `all`: the two outputs' contents
state() { echo "a=[$(cat "$1/out/a" 2>/dev/null)] b=[$(cat "$1/out/b" 2>/dev/null)]"; }
clean() { rm -rf "$1/bin" "$1/out" "$1/t.o"; }
# an old tool, older than the t.o it is linked from
stale() {
    clean "$1"; mkdir -p "$1/bin"
    printf '#!/bin/sh\necho old\n' > "$1/bin/tool"; chmod +x "$1/bin/tool"
    touch -d '1 hour ago' "$1/bin/tool"; touch "$1/t.o"
}

check() {  # name, dir, setup
    local name=$1 dir=$2 setup=$3 want wrc got rc j
    $setup "$dir"
    ( cd "$dir" && make all ) > make.out 2>&1; wrc=$?
    want="rc=$wrc $(state "$dir")"
    for j in "" "-j1" "-j4"; do
        $setup "$dir"
        ( cd "$dir" && timeout 60 $SMAK $j all ) > smak.out 2>&1 < /dev/null; rc=$?
        got="rc=$rc $(state "$dir")"
        if [ "$got" == "$want" ]; then
            echo "PASS: $name ${j:-seq}"
        else
            echo "FAIL: $name ${j:-seq}"; echo "  make: $want"; echo "  smak: $got"
            sed 's/^/    /' smak.out | head -8; fail=1
        fi
    done
}

for v in plain withsrc viavar norecipe behind; do
    check "$v: the order-only prerequisite is made first" $v clean
    case $v in withsrc|norecipe|behind)
        check "$v: a stale order-only prerequisite is remade first" $v stale ;;
    esac
done
check "nested: a sub-make of a sub-make, in one makefile" nested clean

# After the tool's source changed the tool is remade and the outputs are
# not (an order-only prerequisite does not make its target out of date),
# as with make; the run after that does nothing at all.
times() { stat -c %y "$@" 2>/dev/null; }
for j in "" "-j2"; do
    clean withsrc
    ( cd withsrc && timeout 60 $SMAK $j all ) > /dev/null 2>&1 < /dev/null
    before=$(times withsrc/out/a withsrc/out/b)
    sleep 1; touch withsrc/t.o
    ( cd withsrc && timeout 60 $SMAK $j all ) > smak.out 2>&1 < /dev/null; rc=$?
    after=$(times withsrc/out/a withsrc/out/b)
    if [ $rc -eq 0 ] && [ -n "$before" ] && [ "$before" == "$after" ] \
       && [ withsrc/bin/tool -nt withsrc/t.o ]; then
        echo "PASS: its source touched: the tool is remade, its targets are not ${j:-seq}"
    else
        echo "FAIL: its source touched: the tool is remade, its targets are not ${j:-seq} (rc $rc)"
        sed 's/^/    /' smak.out | head -8; fail=1
    fi
    before=$(times withsrc/bin/tool withsrc/t.o withsrc/out/a withsrc/out/b)
    ( cd withsrc && timeout 60 $SMAK $j all ) > smak.out 2>&1 < /dev/null; rc=$?
    after=$(times withsrc/bin/tool withsrc/t.o withsrc/out/a withsrc/out/b)
    if [ $rc -eq 0 ] && [ -n "$before" ] && [ "$before" == "$after" ]; then
        echo "PASS: the run after that does nothing ${j:-seq}"
    else
        echo "FAIL: the run after that does nothing ${j:-seq} (rc $rc)"
        sed 's/^/    /' smak.out | head -8; fail=1
    fi
done
# make agrees about the first of the two
clean withsrc; ( cd withsrc && make all ) > /dev/null 2>&1
before=$(times withsrc/out/a withsrc/out/b); sleep 1; touch withsrc/t.o
( cd withsrc && make all ) > /dev/null 2>&1
if [ "$before" == "$(times withsrc/out/a withsrc/out/b)" ] && [ withsrc/bin/tool -nt withsrc/t.o ]; then
    echo "PASS: (make does the same)"
else
    echo "FAIL: make does not do what this test expects of smak"; fail=1
fi

# ---- other shapes: each tree is built from a fresh copy, and everything
# it holds afterwards is compared with what make leaves
mkdir shapes
shape() { mkdir -p "shapes/$1"; cat > "shapes/$1/Makefile"; }

shape intermediate <<'EOF'
all:
	@$(MAKE) --no-print-directory sub
sub: out/p.o
out/%.o: %.c | gen/%.h
	@sh -c 'mkdir -p out; cat gen/$*.h $< > $@'
gen/%.h: %.def
	@sh -c 'sleep 0.4; mkdir -p gen; cat $< > $@'
EOF
echo C > shapes/intermediate/p.c; echo D > shapes/intermediate/p.def

shape builtin <<'EOF'
all:
	@$(MAKE) --no-print-directory sub
sub: obj/sub/a.o
obj/sub/a.o: a.c | obj/sub
	@sh -c 'cat a.c > $@'
obj/sub: | obj
	mkdir $@
obj:
	@sh -c 'sleep 0.3; mkdir obj'
EOF
echo A > shapes/builtin/a.c

shape objdir <<'EOF'
OBJDIR = obj
all:
	@$(MAKE) --no-print-directory sub
sub: $(OBJDIR)/a.o $(OBJDIR)/b.o
$(OBJDIR)/%.o: %.c | $(OBJDIR)
	@sh -c 'cat $< > $@'
$(OBJDIR):
	@sh -c 'sleep 0.3; mkdir -p $@'
EOF
echo a > shapes/objdir/a.c; echo b > shapes/objdir/b.c

shape fails <<'EOF'
all:
	@$(MAKE) --no-print-directory sub
sub: out/a out/b
bin/tool:
	@sh -c "echo tool-fails; exit 3"
out/a out/b: in.v | bin/tool
	@sh -c 'mkdir -p out; echo x > $@'
EOF
touch shapes/fails/in.v

shape ring <<'EOF'
all:
	@$(MAKE) --no-print-directory sub
sub: a b
a: | b
	@sh -c 'echo a > a'
b: | a
	@sh -c 'echo b > b'
EOF
shape ring-mixed <<'EOF'
all:
	@$(MAKE) --no-print-directory sub
sub: a b
a: b
	@sh -c 'echo a > a'
b: | a
	@sh -c 'echo b > b'
EOF
shape ring-group <<'EOF'
all:
	@$(MAKE) --no-print-directory sub
sub: a b
a: | grp
	@sh -c 'echo a > a'
grp: b
b: | a
	@sh -c 'echo b > b'
EOF
shape ring-stamp <<'EOF'
all:
	@$(MAKE) --no-print-directory sub
sub: obj/x.o
obj/%.o: %.c | obj
	@sh -c 'cat $< > $@'
obj: | obj/.keep
	@mkdir -p obj
obj/.keep: | obj
	@sh -c 'mkdir -p obj; echo k > obj/.keep'
EOF
echo x > shapes/ring-stamp/x.c

shape ring-normal <<'EOF'
all:
	@$(MAKE) --no-print-directory sub
sub: a b
a: b
	@sh -c 'echo a > a'
b: a
	@sh -c 'echo b > b'
EOF

# zstd's shape: the tool's recipe is a sub-make of its own name, and another
# goal of that sub-make waits for the tool
shape self-named <<'EOF'
all:
	@$(MAKE) --no-print-directory sub
sub: bin/tool
ifdef INNER
bin/tool:
	@sh -c 'sleep 0.5; mkdir -p bin; echo made > bin/tool'
else
bin/tool:
	@$(MAKE) --no-print-directory bin/tool extra INNER=1
endif
extra: | bin/tool
	@sh -c 'cat bin/tool > extra'
EOF

shape subdir <<'EOF'
all:
	@$(MAKE) --no-print-directory -C sub
EOF
mkdir shapes/subdir/sub; touch shapes/subdir/sub/in.v
cat > shapes/subdir/sub/Makefile <<'EOF'
all: out/a out/b
../bin/tool:
	@sh -c 'sleep 0.5; mkdir -p ../bin; echo made > ../bin/tool'
out/a out/b: in.v | ../bin/tool
	@sh -c 'mkdir -p out; cat ../bin/tool > $@'
EOF

shape nested-two <<'EOF'
all:
	@$(MAKE) --no-print-directory l1
l1: pre
	@$(MAKE) --no-print-directory l2
	@$(MAKE) --no-print-directory l3
pre:
	@sh -c 'sleep 0.3; echo pre > pre'
l2: out/a
l3: out/b
bin/tool:
	@sh -c 'sleep 0.5; mkdir -p bin; echo made > bin/tool'
out/a: in.v pre | bin/tool
	@sh -c 'mkdir -p out; cat pre bin/tool > $@'
out/b: out/a
	@sh -c 'cat out/a > $@; echo b >> $@'
EOF
touch shapes/nested-two/in.v

holds() { ( cd "$1" && find . ! -name Makefile | sort | while read -r f; do
                [ -f "$f" ] && echo -n "$f=$(tr '\n' '|' < "$f") " || echo -n "$f "; done ); }
run() {  # shape, command...: the exit status and what the tree then holds
    local s=$1; shift
    rm -rf tree; cp -a "shapes/$s" tree
    ( cd tree && timeout 60 "$@" all ) > run.out 2>&1 < /dev/null
    echo "rc=$? $(holds tree)"
}
for s in intermediate builtin objdir subdir self-named fails \
         ring ring-mixed ring-group ring-stamp ring-normal nested-two; do
    want=$(run $s make)
    for j in "" "-j1" "-j4"; do
        got=$(run $s $SMAK $j)
        if [ "$got" == "$want" ]; then
            echo "PASS: $s ${j:-seq}"
        else
            echo "FAIL: $s ${j:-seq}"; echo "  make: $want"; echo "  smak: $got"
            sed 's/^/    /' run.out | head -8; fail=1
        fi
        case $s in
        fails)  # the failure is reported once, as make's is
            if [ "$(grep -c 'Error 3' run.out)" -ge 1 ] && ! grep -q "^Job '" run.out; then
                echo "PASS: $s: nothing printed but the failure ${j:-seq}"
            else
                echo "FAIL: $s: nothing printed but the failure ${j:-seq}"; sed 's/^/    /' run.out | head -8; fail=1
            fi ;;
        esac
    done
done
exit $fail
