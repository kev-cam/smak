# smak bug list

Tracked smak issues. Each entry: short title, symptom, where it surfaces, current
hypothesis. Tick off (replace `- [ ]` with `- [x]`) when fixed.

## Open

### A relaying sub-make under -j: rings of prerequisites, `$(MAKE) goal` of the same makefile, order-only behind a recipe-less target, what a target exports — FIXED 2026-12-17

- [x] **FIXED (2026-12-17, P620A), on top of 09187c3 (the entry below):**
  four more things about the jobs a sub-make relays to the job server,
  found by two review passes over P620A's own version of the order-only
  fix. Tests: `test/test_relay_order_only_shapes.sh` (71 checks
  against GNU make; 09187c3 fails 17, give or take one with timing: the
  rings, the nested sub-makes, the recipe-less target in between) and
  `test/test_relay_target_export.sh` (12 checks; 09187c3 fails 8).
  `test/test_suffix_chain_vpath.sh` (64 checks, all passing at 09187c3)
  adds automake's shape to the suffix-rule cases: the recipe-less
  `src/lexer.o: src/$(am__dirstamp)` beside the chain, and `src/lexer.c`
  as a goal.
  1. *Rings.* With order-only prerequisites counted in the layers,
     `a: | b` and `b: | a` in a relayed sub-make made the layer
     computation of `run_job_master` raise both layers on every pass, for
     ever (the job server at 100% CPU, nothing printed). Two normal
     prerequisites in a ring did that before 09187c3 as well. The relay
     now drops the prerequisite that closes a ring, as make does, and says
     so ("Circular b <- a dependency dropped."): the same line and the
     same order of recipes as make's, though the recipe's automatic
     variables still name the dropped prerequisite (next entry). The layer
     loop is bounded too: a ring that reaches the job server some other
     way (a 09187c3 sub-make under a newer job server) leaves its jobs
     waiting for each other, without the spinning.
  2. *`$(MAKE) goal` inside a sub-make, same makefile.* The relay's capture
     expanded such a line in place (it already left `$(MAKE) -C dir`
     alone), so the inner goal's jobs were submitted by the outer relay
     and again by the sub-make the line starts. Each target belongs to one
     relay in `%target_to_child`, so the first was never told its jobs
     were done: the inner recipes ran twice, or smak never ended (by
     timing, the hang mostly at -j1; `all: ; $(MAKE) l1`,
     `l1: ; $(MAKE) l2`, with normal prerequisites only as well). The line
     is now left to the sub-make it starts.
  3. *Order-only behind a recipe-less normal prerequisite.* `out: tools`,
     `tools: | bin/tool`: no job is sent for `tools`, and out's job did
     not wait for bin/tool. The relay now sends the order-only
     prerequisites of the recipe-less targets among a job's normal
     prerequisites with the job.
  4. *What a target exports.* The job server's workers run a relayed job
     with the sub-make's environment (`CHILD_ENV`) and knew nothing of the
     target's own: `mid: export Z = tsv` reached `$(Z)` in mid's recipe
     and not `$$Z`. While 2 stood, a recipe `$(MAKE) prog` under
     `debug: export CFLAGS = -g` still gave prog's recipes `$(CFLAGS)`,
     through the expansion in place (and gave it them without the `export`
     too, where make does not). The relay now sends the target's
     `recipe_env` with the job (`CHILD_JOB_ENV` lines), so the recipe, the
     sub-make it may start, and that sub-make's jobs see the value as in
     make. A newline in such a value arrives as a space, as in the
     `CHILD_ENV` lines.
- **Mixed versions:** the `CHILD_JOB_ENV` lines travel before the job,
  where a job server that does not know them (09187c3 or older, left
  running across the update) skips them: the job then runs without the
  target's exports, as before. For the `ORDER_ONLY` lines of 09187c3 see
  the first item of the next entry.

### Found on the way, not fixed (2026-12-17)

Each reproduced at 09187c3 and after the fix above; GNU make 4.4.1 is the
reference.

- [ ] **A job server from before 09187c3, left running across the update,
  fails a newer sub-make's jobs.** The `ORDER_ONLY <path>` lines stand
  among a relayed job's flags, after `SUBMIT_JOB`, where an older job
  server takes the first one for the command: "Cannot exec 'ORDER_ONLY':
  Permission denied", `[out/a] Error 127`, for each job that has an
  order-only prerequisite with a job. Seen with a 4a1099c job server and a
  sub-make of 09187c3 or of this fix; the other pairs work (a 4a1099c
  sub-make under a newer job server behaves as 4a1099c did). Until then:
  stop the job servers after updating smak (`smak-attach --kill-all`).
  Sent before the job, as `CHILD_JOB_ENV` is, an old job server would skip
  the lines; the job server would have to go on reading 09187c3's form.
- [ ] **Two sub-makes that submit the same target: smak never ends.**
  ```
  all: s1 s2
  s1: ; @$(MAKE) --no-print-directory out/a
  s2: ; @$(MAKE) --no-print-directory out/b
  bin/tool: ; @sh -c 'sleep 0.5; mkdir -p bin; echo made > bin/tool'
  out/a out/b: in.v | bin/tool ; @sh -c 'mkdir -p out; cat bin/tool > $@'
  ```
  `smak -j4 all` (and -j1) makes everything and then hangs; so do two
  `$(MAKE) -C d ...` into the same directory. With `bin/tool` as a normal
  prerequisite 4a1099c hangs the same way; with the `|` it failed first
  (`cat: bin/tool: No such file`), so since 09187c3 this shape ends in the
  hang instead of that error. Both relays submit `bin/tool`;
  `%target_to_child` maps a target to one socket, so the completion is
  credited to the second relay and the first waits for ever
  (`check_child_completion`). Either credit every relay that submitted
  the target (also where an up-to-date job is dropped), or do not queue a
  second job for a target that has one pending and let the second relay
  wait for the first job; a job of the second relay that depends on such
  a target must then not take an old file of that name for done.
- [ ] **A ring through a multi-target pattern rule in a relayed sub-make.**
  `all: ; @$(MAKE) foo.a`, `%.a %.b: %.src`, `foo.src: foo.b`. make drops
  `foo.b <- foo.src`, runs the group's recipe, then foo.src's, then the
  group's again. 09187c3 hangs. Now the relay prints the "Circular" line
  and usually ends, with the group's recipe run once, before foo.src is
  made; a review run saw it hang in 5 of 16 tries. The group is submitted
  as one job under one of its targets, with that target's prerequisites,
  and the prerequisite is dropped for the other one only.
- [ ] **A recipe-less normal prerequisite is not always seen through in a
  relayed sub-make** (`$flatten` in `relay_to_job_server`):
  `out: grp1 grp2`, `grp1: lib`, `grp2: lib`, `lib: x y` fails with "Job
  '.../out' FAILED: dependency '.../lib' cannot be built" (a recipe-less
  target met a second time is sent as itself); and `out: lib`,
  `lib: lib/libx.a` runs out's recipe before lib/libx.a is made when a
  directory `lib` exists. After a `|` both shapes are right.
- [ ] **Under -j the status of a `$(MAKE)` line is not make's:**
  after `-@$(MAKE) bad` (bad fails) the recipe goes on, as it should, but
  the build ends with status 2 where make ignores the error;
  `@$(MAKE) nosuchgoal` exits 0 and the recipe goes on, where make stops
  with "No rule to make target". Without -j both are right.
- [ ] **A goal that re-runs make for itself behind `ifeq ($(MAKELEVEL),0)`
  never ends** (`all: ; @$(MAKE) all` at level 0, `all: ; @echo real`
  below), with and without -j.
- [ ] **A ring of prerequisites at the top level under -j** (`a: b`,
  `b: c`, `c: a`, no sub-make) ends in "Recursion queuing ..." with a
  traceback and status 2. Without -j smak runs the recipes in make's
  order, without the "Circular" line.
- [ ] **After a ring is cut, the automatic variables still name the
  dropped prerequisite.** `a: a.in`, `a.in: a` with the recipe
  `echo "[$<] [$^]"` for a.in: make prints `[] []`, smak `[a] [a]`,
  without -j and in a relayed sub-make under -j (where the recipe is
  expanded during the capture, before the relay looks for rings). `$?`
  and `$|` likewise.
- [ ] **The output of a redirected `$(MAKE)` line in a relayed sub-make
  goes to the terminal.** `all: ; @$(MAKE) goal > sub.log 2>&1` inside a
  sub-make under -j: goal's output is printed through the job server and
  sub.log stays empty (09187c3 printed it twice). Without -j it is right.
- [ ] **A chain of 120 targets** (`t120: t119`, ..., `t2: t1`, each with a
  recipe): without -j smak warns "Maximum recursion depth (100) reached",
  skips the recipes of t1..t20 and exits 0; under -j it stops with
  "Recursion queuing ..." (in a relayed sub-make with "Deep recursion on
  subroutine Smak::build_target") and status 2. A chain of 60 is right.
- [ ] **`-k` given to a sub-make only is not honoured under -j.**
  `all: ; @$(MAKE) -k sub`, `sub: bad other`: after `bad` fails the
  job-master stops ("Waiting for unfinished jobs....") and `other` is made
  only if it was already running. make runs `other` and reports
  "Target 'sub' not remade because of errors." Where the failing and the
  good goal each stand behind a `$(MAKE) goal` line of their own
  (`s1: ; $(MAKE) bad`, `s2: s1x ; $(MAKE) good`), 09187c3 often made
  `good` all the same, the outer relay having queued it through the
  expansion in place (5 of 8 runs at -j4); since the fix above it does
  not (0 of 8).
- [ ] **A prerequisite written `./name` is not matched to the rule for
  `name`**: `out: | ./bin/tool` with a rule `bin/tool:` gives "No rule to
  make target './bin/tool', needed by 'out'" (without -j too).
- [ ] **`.SECONDEXPANSION`: `$$(@D)` after the `|` expands empty.**
  `obj/a.o: a.c | $$(@D)/.dir` with `%/.dir: ; mkdir -p $(@D); touch $@`
  runs the recipe for `/.dir` ("touch: cannot touch '/.dir'").
- [ ] **Without -j a stale order-only prerequisite of an up-to-date target
  is not remade.** `out/a: in.v | bin/tool`, `bin/tool: t.o`, t.o newer
  than bin/tool, out/a up to date: make remakes bin/tool, smak says
  "Nothing to be done for 'all'". With -j smak prints that line and then
  remakes it.
- [ ] **`smak -n` does not go into a sub-make**: for
  `all: ; @$(MAKE) sub` make -n prints sub's commands, smak -n prints the
  `$(MAKE)` line only (with and without -j).
- [ ] **A shipped intermediate older than its source, found through
  VPATH, is used as it is.** VPATH dir holds `src/lexer.l` and an older
  `src/lexer.c`; `.l.c` and `.c.o` suffix rules. make remakes
  `src/lexer.c` in the build directory and compiles that; smak compiles
  the old one from the VPATH directory (under -j it also runs the `.l.c`
  recipe and then removes its output).
- [ ] **A test whose smak hangs leaves the job server behind.** The tests
  run `timeout N $SMAK ...`; the timeout kills the client only, and the
  server, workers and sub-makes stay (their directory is then deleted by
  the test's trap). House style of the suite, seen on mutants of the fix
  above.

### Two-step suffix rules with VPATH or `-f dir/Makefile`; order-only prerequisites of a relaying sub-make under -j — FIXED 2026-12-17

- [x] **Found by the claude on P620A (2026-12-17)** building nvc from scratch
  with smak 4a1099c, then a review of its patch:
  - `.l -> .c -> .o` suffix rules found no source when VPATH (or `vpath`)
    was absolute, or when the makefile was read with `-f build/Makefile`:
    `can_build_from_suffix_rule` joined the cwd-relative result of
    resolve_vpath to the makefile's directory.  nvc's src/lexer.o was
    "up to date" and never made.  Now it is joined to the cwd, as make does.
  - A sub-make that relays its jobs to the job server sent no order-only
    prerequisites, so under -j (and -j1 through the relay) nvc's
    `lib/std/X: x.vhd | bin/nvc` ran before bin/nvc existed.  The relay now
    sends `ORDER_ONLY <path>` for each order-only prerequisite it has a job
    for, whether or not its file exists (an out-of-date bin/nvc relinks
    first); a recipe-less one stands for what it depends on.  One with no
    job (it exists, is only .PHONY, or has no rule) is not sent, so nothing
    waits for a job that never comes.  The job server counts them in the
    layers, renames them with the sub-make alias (`$(MAKE) $@` inside its
    own target), makes missing intermediates among them, and its builtin
    pre-execution (`mkdir out/sub` with `| out`) waits for them.
  - Cases: /tmp/smak-test/oo/cases.sh and vpath.sh (MAKE JOBS) at the time;
    GNU make, and smak -j1/-j8, pass all of them.

### A suffix rule whose source is made by a pattern rule is not chained

- [ ] **Symptom (review, 2026-12-17):** `.c.o:` in the makefile and
  `%.c: %.l` to make lexer.c: smak decides the suffix rule does not apply
  (can_build_from_suffix_rule follows only suffix rules), falls back to the
  built-in `%.o: %.c` and runs `cc -c` instead of the makefile's recipe.
  GNU make uses `.c.o`.  With or without VPATH.

### As CMAKE_MAKE_PROGRAM, smak fails FetchContent's sub-build

- [ ] **Symptom (P620A, 2026-12-17):** `cmake -DCMAKE_MAKE_PROGRAM=smak`
  on a project using FetchContent stops with "No rule to make target
  ...-populate-update".  Repro (5 lines):
  ```
  cmake_minimum_required(VERSION 3.20)
  project(p NONE)
  include(FetchContent)
  FetchContent_Declare(dep GIT_REPOSITORY file:///tmp/fc/dep GIT_TAG v1)
  FetchContent_MakeAvailable(dep)
  ```
  with a git repo at /tmp/fc/dep tagged v1.
- Also from P620A: do not run smak's test suite beside a smak build;
  test_server_reuse runs `smak-attach --kill-all`.

### Verilator model makefiles: indented rules, nested includes, VPATH in includes, prerequisite-less pattern recipes (-j deadlock), `$<`, `$|`, `--version`, target-specific export — FIXED 2026-12-07

- [x] **FIXED (2026-12-07):** a line indented with spaces is read as an
  ordinary makefile line in both parsers (only a tab in a rule context
  starts a recipe); a file included by an included file keys its rules by
  the top makefile (`$include_key_makefile`); `static_pattern_lines` keys
  its data the same way; a line led by `$(VAR)` in an included file sees
  command-line variables; VPATH set in an included file takes effect
  (`update_vpath_var`); a pattern rule with a recipe and no normal
  prerequisites counts as the target's recipe in needs_rebuild
  (`pattern_recipe_without_prereqs`); under -j a target whose missing
  intermediate is queued is queued itself instead of left "pending"; `$|`
  is set in both recipe contexts. Test: `test/test_verilated_mk.sh` (24
  checks; the smak installed before, 20d4ff5, fails all 24). Verilator's
  suite built by smak: see the end of this entry.
- **Symptom:** `smak -C obj -f Vtop.mk -j 1` on a Verilator model:
  `ar: Vtop__ALL.o: No such file`, then `ld: cannot find Vtop__ALL.a`, with
  "AUTO-RETRYING ... likely parallel build race". Verilator's test driver
  builds every model with `$(MAKE)`, so its whole suite failed under
  `smak test`. Without -j the model linked, but compiled with smak's
  built-in `%.o: %.cpp` instead of verilated.mk's rules (no `OPT_FAST`, no
  ccache).
- **Causes:**
  1. verilated.mk indents its rules inside conditionals with two spaces
     (`  $(VM_PREFIX)__ALL.cpp: ...`, `  $(VK_GLOBAL_OBJS): %.o: %.cpp`).
     The rule test required a non-blank first character, so those lines
     were dropped without a word. Under -j `%.o: %.cpp` was then skipped
     for `__ALL.o` (no source, and none buildable), the object was "assumed
     to exist", and the archive was made without it.
  2. Once the rules were read: in an included file, `$(OBJS): X.mk` before
     `$(OBJS): %.o: %.cpp` made `$<` `X.mk` (and `$*` empty).
     `static_pattern_lines` stored the recipe's prerequisites and stem
     under the included file's name, while rules are keyed by the top
     makefile, so `front_recipe_prereqs` never saw them.
  3. Verilator's test driver builds with `-f test_regress/Makefile_obj`,
     which includes `$(VM_PREFIX).mk`, which includes verilated.mk. In
     parse_included_makefile the rule keys come from `$saved_makefile`,
     which for a nested include is the middle file's path, so every rule of
     verilated.mk was stored where no lookup goes (`__ALL.cpp` again never
     built, 139 of 171 suite runs failed).
  4. Found while reducing it: in an included file a line led by `$(VAR)`
     (`$(P): deps`) ignored a command-line `P=...` (the main parser looks
     in `%cmd_vars` first): "No rule to make target".
  5. Also found while reducing it (verilated.mk does not use it): `$|`,
     the order-only prerequisites, was not an automatic variable at all;
     it reached the shell as `$|`.
  6. VPATH assigned in an included file was stored as a variable but never
     registered as a search path (only parse_makefile did that), so a
     model whose own .mk adds nothing to VPATH (`--lib-create`,
     t_lib_prof_exec) compiled `verilated.cpp` from the current directory.
  7. needs_rebuild: "prerequisites but no recipe: never out of date" did
     not see a recipe from a pattern rule with no normal prerequisites
     (`%.a: | %.verilator_deplist.tmp`): `prog: lib.a`, `lib.a: a.o` with
     a changed a.c rebuilt nothing at all. Under -j, with the archive up to
     date and its object deleted, the missing-intermediate path queued the
     object, marked the archive "pending" and returned; nothing queued the
     archive, and the binary waited for it: "Deadlock detected ... 3 jobs
     queued, 20 workers ready, but nothing running" (t_ccache_report).
- **Found on the way, FIXED the same day** (`test/test_make_identity.sh`,
  41 checks; the installed 20d4ff5 fails 38):
  - `smak --version` printed `smak 1.0`. Verilator's driver looks for
    `make X.Y` in it, got "none", and t_flag_csplit* then crashed in
    `float('none')` (a bug in those tests: they mean to skip). It now
    prints `GNU Make 4.4.1 compatible: smak 1.0` / `Built for <host>`, and
    `$(MAKE_VERSION)`, `$(MAKE_HOST)`, `$(.FEATURES)` (only what smak
    implements) and `$(.VARIABLES)` are set; they were empty.
  - Target-specific `export` (`$(VK_OBJS): export CCACHE_LOGFILE=...`)
    exported nothing, and a target-specific value of an exported or
    environment variable never reached the recipe (t_ccache_report's
    report said "All object files up to date"). `parse_target_var` reads
    `export`/`override`/`private` and `!=`/`::=`/`:::=` on target lines;
    `recipe_env` gives the recipe's environment under target-specific
    values, in the sequential path and as the job's `env` under -j, and
    adds the names to SMAK_EXPORTS so a sub-make passes them on.
    `target: override VAR = v` now beats a command-line VAR (and a plain
    target value no longer does).
- **Verilator's suite with `MAKE=smak` (surfer-ams `run-verilator.sh`):**
  7 of 170 passed before; now 161, the same 161 as with GNU make (143 VCDs
  identical, 135 stores pass).

### GNU make 4.4.1 test suite: first batches — FIXED 2026-12-08

GNU make's own suite (tests/ of the Debian make-dfsg 4.4.1 source, run with
/tmp/run-gmake-tests-on-smak.sh: `run_make_tests.pl -make smak`; GNU make
itself passes all 1445 tests there). The first run stopped at its probes;
the second gave 1096 failures in 103 of 135 categories. Fixed so far:

- [x] Command line: bundled short options (`-sf x.mk`, `-kj4`, `-fFILE`),
  `-v` = --version, exit status 2 for a failed build, `*** [t] Error N` once
  on stderr, GNU wording for no makefile / missing `-f` file / empty
  makefile; goals without a makefile use the built-in rules (99a826c).
- [x] "Nothing to be done for 'X'." / "'X' is up to date." for goals
  (6676259; 287 failing cases expected one).
- [x] Locations: make_line_reader counts lines; `$(error)` stops with
  "FILE:LINE: *** text.  Stop." (it only warned), `$(warning)` gets
  "FILE:LINE:", recipe failures say "[FILE:LINE: target] Error N" (each
  recipe line's place is recorded by the parsers, cached, carried by jobs),
  a `-` line's failure prints "... Error N (ignored)", recipe lines are
  expanded one by one with their place. Under -j: no "Task N FAILED" /
  "Job failed" noise, "*** Waiting for unfinished jobs....".
- [x] Parse errors: "missing separator" (with the "did you mean TAB instead
  of 8 spaces?" hint), "ifeq/ifneq must be followed by whitespace",
  "invalid syntax in conditional". Only for lines without ':' or '=' that
  are not directives and expand to something: smak may not know every form
  make accepts, and an error there would break builds that work.
- [x] `.RECIPEPREFIX`, `.DEFAULT_GOAL`, variable names with `.` and `-`,
  `:::=`.
- [x] A batch smak that died before connecting to its job-master (or
  without stopping it) left the job-master waiting in accept() for ever,
  holding the caller's terminal: Verilator's driver (make under a pty)
  hung on 2 of ~200 builds, 2026-12-08. The job-master now gives up when
  the smak that started it is gone; the front-end stops it on the port-file
  timeout and in an END block (not when reused or detached, not in forked
  children).
- [ ] **Job-master that never writes its port file:** in the 2026-12-08
  Verilator run (20 tests at once, each `smak -j 2`/`-j 20`), 2 of ~200
  builds failed "Job-master failed to start (no port file)"; before the
  fix above the same failure left the job-master waiting and hung the
  driver. Normally a job-master is up in 0.3 s. Not reproduced alone; the
  message now says whether the job-master died (with its status) or stayed
  silent.
- **Still open from these categories:** under -j a goal's recipe is
  expanded before the job-master has made its prerequisites (`$(error)` in
  it fires first); a multi-line recipe failing under -j is reported at its
  last line (the worker does not say which line failed).

### GNU make 4.4.1 test suite: switches, MAKEFLAGS, sub-makes — FIXED 2026-12-08

The suite run of 2026-12-08 15:10 had 991 failures; 218 of them in
variables/MAKEFLAGS.

- [x] All of GNU make's switches are accepted (`-e -i -t -q -B -I -W -o -d
  --debug --trace --eval -E -p -L -b -m -S --no-silent --shuffle`...;
  Getopt is case-sensitive now: -s/-S, -r/-R, -e/-E differ). The table is
  make's own (Smak::@SWITCHES, main.c order).
- [x] `$(MAKEFLAGS)`, `$(MFLAGS)`, `$(MAKEOVERRIDES)` as define_makeflags
  writes them: flag letters first, then `-Ifoo -l2.5 -Onone --trace
  --debug=b ...`, then ` -- VAR=value` (newest first, `:=` for simple ones);
  duplicates dropped. Switches from the environment's MAKEFLAGS and
  GNUMAKEFLAGS count as command-line ones; a makefile's `MAKEFLAGS += -k`
  (any flavour; `?=` does nothing) acts at once, but cannot undo -k/-S,
  -s/--no-silent, -w/--no-print-directory from the command line or the
  environment; MAKEFLAGS is redefined after the makefiles are read (-R
  implies -r then). It reaches $(shell) and recipes. Command-line variables
  take every GNU form (`hello:=world`, `+=`, `?=`).
- [x] `-e`: the environment's variables (and MAKEFLAGS) beat the
  makefile's assignments, not `override` ones.
- [x] `-k` keeps going in a sequential build (it stopped at the first
  failure): the other prerequisites and goals are made, a target whose
  prerequisite failed is not, "Target 'X' not remade because of errors."
  for a goal.
- [x] "No rule to make target 'b', needed by 'a'.  Stop." for a
  prerequisite that is no target, matches no rule and is no file (smak ran
  the recipe of `a` as if `b` were there).
- [x] Sub-makes: `$(MAKELEVEL)`, `smak[N]:` in a sub-make's messages,
  "Entering directory" / "Leaving directory" with -w, and by default in a
  sub-make or under -C unless -s or --no-print-directory (printed around
  the whole run, where make prints them around its first and last output;
  a sub-make relaying to a job-master sends them there, in order with its
  jobs' output). A sequential build runs `$(MAKE)` lines as real sub-makes
  now; it used to build them in a forked copy of itself (no MAKELEVEL, no
  MAKEFLAGS from the line, none of a sub-make's messages). `-n` and the
  job-master still do.
- [x] `.DELETE_ON_ERROR` (its test left a half-made `all` behind, and every
  later test with an `all` target then found it up to date).
- [x] Recipe lines are echoed without their leading blanks (`	  cmd`,
  `@ cmd`).
- [x] **Under -j** (job-master): `-k` prints the failing recipe's "*** [..]
  Error N" and, for a goal, "Target 'all' not remade because of errors."
  (the client prints it on the job-master's new NOT_REMADE message), after
  the goal's other prerequisites are done; "Composite target ... FAILED"
  and "Job 'x' FAILED: dependency ..." are debug output now. A prerequisite
  that cannot be made fails with "No rule to make target" (the job-master
  assumed it existed). A recipe line the job-master runs itself (`false`,
  `echo`) that fails is reported and stops the build (it was silent and
  the build went on).
- [x] **Persistent smak: one failed build stopped all later ones.** The
  job-master's stop flag (set when a recipe fails without -k) was never
  cleared, so in `smak -cli` every build after a failure "failed" at once
  without running. A new build (and `reset`) clears it, with the exit
  status and fail-fast count (test_cli_after_failure).
- [ ] Under -j, the error for a failing line the job-master runs itself can
  come before that line's echo: the echo goes through the client (OUTPUT),
  the error straight to stderr.
- [x] Implicit rule search used a pattern rule whose prerequisites neither
  exist nor can be made (`a: b.o` with no b.c ran `cc -c b.c`: make says
  "No rule to make target 'b.o'"). Now GNU make's search (implicit_search,
  sequential and job-master): matching rules shortest stem first, then in
  definition order; match-anything rules only without a specific match and
  never for a chained file unless terminal (`%:: x`); a rule applies if its
  prerequisites exist, ought to exist (targets, explicit prerequisites of
  the target), are found through VPATH, or (second pass) can be made by a
  chain; then a compatibility pass. Also: a pattern rule with no recipe
  cancels the rule with the same prerequisites (built-ins too), one with a
  recipe replaces it (%pattern_rule was misaligned with %pattern_deps for
  recipeless pattern rules); built-in `%.o: %.c` etc. come after the
  makefile's `%.o:` rules instead of being dropped; -r drops built-in
  rules; .DEFAULT's recipe makes files no rule makes. implicit_search 67 ->
  9 (the rest need GNU's other built-in rules, f77 etc., and circular
  dependency messages).
- [x] Pattern-specific variables of several matching patterns were applied
  in hash order (results changed between runs); now longer stems first, so
  the more specific pattern wins, then definition order.
- [ ] Under -j, "Nothing to be done for 'all'." is missing when the recipe
  that ran expands to nothing (`hello: ; $(info hi)`).
- [x] Several -f options: only the last was read (make reads them all, in
  order); `-f -` (makefile on standard input) was a file named '-'.
- [x] `$(file >f,text)`, `$(file >>f,text)`, `$(file <f)` were not
  implemented ("unsupported make function").
- [x] `$(word)` / `$(wordlist)` took any argument (Perl warnings, wrong
  words); make checks the numbers and stops with its messages.
- [x] An inline recipe `t:; echo a\` + `b` lost its backslash-newline (the
  shell got `echo a b`); a recipe line of just `@` ran an empty command
  (sh syntax error).
- [x] `$$` in target and prerequisite names kept smak's internal marker
  ("Invalid \0 character in pathname"); it is a literal `$` now.
- [x] .SECONDEXPANSION was not implemented. Explicit rules after it: the
  prerequisite text is expanded again once the makefile is read, with the
  target's variables and $@ $< $^ $+ $| $* of the rules before it
  (apply_second_expansion; such makefiles are not cached).
- [x] .SECONDEXPANSION in pattern rules: the text is expanded when the rule is
  tried, % as the stem, with $@ $* and the target's explicit $< $^ $+ $|.
- [ ] .SECONDEXPANSION: static pattern rules; for explicit rules expansion runs at
  the end of the parse, not when the target is considered (order of
  $(info) / $(eval) side effects differs); "prerequisites cannot be defined
  in recipes".
- [x] Grouped targets (`a b &: x ; recipe`) were not parsed (`b&` was a
  target name). The recipe runs once for the group (sequential: the
  others count as made; -j: the others wait for the queued one).
- [ ] Grouped targets: a group is not remade when only another member is
  missing; `&::`; pattern groups; "grouped targets must provide a recipe".
- [x] `target: unexport VAR = v` was not a target-specific variable (`unexport`
  became a prerequisite); an unexported variable now leaves the recipe's
  environment.
- [x] Double-colon rules: only the first `t::` recipe ran; each one runs now,
  in order.
- [ ] Double-colon rules: each `t::` rule should run only if its own
  prerequisites are newer, with its own $^ / $<.
- [ ] Target-specific variable names with references (`t: VAR$(X) = v`).
- [ ] Errors in functions inside a recursive variable name the recipe line,
  not the line where the variable was defined (as make's *expanding_var).
- [ ] Makefiles are not remade (features/reinvoke, the last dash-f case).
- [ ] Only the C/C++ `%.o` built-in rules exist (no `%: %.c` link rule as a
  pattern, no f77/yacc/lex/... ones).
- [ ] Accepted but not acted on yet: -t, -q, -B, -I (and .INCLUDE_DIRS), -W,
  -o, --eval, --trace, --debug/-d, -p, -L, -O, -l, --shuffle,
  --warn-undefined-variables, -i.
- [ ] -jN is not put into MAKEFLAGS (a GNU make under smak would run its
  own N jobs); `MAKEFLAGS=-j8` in the environment is used by a top-level
  smak, not by a smak under a smak (which shares its job-master).

### GNU make 4.4.1 test suite: what is left (490 failing at a6dda64, 2026-12-09)

Run with /tmp/run-gmake-tests-on-smak.sh (make 4.4.1 tests/ against smak).
Counts are failing checks per test group. Parked on 2026-12-09 to return to
other work; none of these block current users.

- [ ] Makefiles are not remade: an out-of-date included makefile is not
  rebuilt and make is not restarted, and the related messages are missing
  (features/include 21, features/reinvoke 9).
- [ ] MAKEFLAGS (variables/MAKEFLAGS 29): -jN is not put into MAKEFLAGS;
  flags set in MAKEFLAGS inside a makefile are not acted on.
- [ ] -q (options/dash-q 10), and -t, -B, -i, -I/.INCLUDE_DIRS, -W, --eval,
  --trace, --debug are accepted but ignored.
- [ ] Pattern rules (features/patternrules 29), suffix rules
  (features/suffixrules 15), implicit search (features/implicit_search 9);
  only the C/C++ `%.o` built-ins exist.
- [ ] Double-colon rules (features/double_colon 8): each `t::` rule should
  run only when its own prerequisites are newer, with its own `$^`.
- [ ] .SECONDEXPANSION timing (se_explicit 16, se_implicit 14, se_statpat 9):
  explicit rules are expanded once at the end of parsing, not per target at
  build time, so `$(info)`/`$(eval)` side effects come out in a different
  order; static pattern rules get no second expansion.
- [ ] `.EXTRA_PREREQS` (13), `.WAIT` (13), `.ONESHELL` (11), `private`
  (variables/private 14).
- [ ] Errors in functions inside a recursive variable name the recipe line,
  not the line where the variable was defined (functions/word 8 and others).
- [ ] -j: "Nothing to be done" missing when the recipe expands empty; output
  of built-in rules printed out of order.
- [ ] Grouped targets: `&::`, grouped pattern rules, remaking the group when
  only another member is missing, the "must provide a recipe" error.

### GNU make features missing or different (found 2026-12-07, compared with GNU make 4.4.1)

smak is meant to be a drop-in GNU make. Each of these was compared with
`make` 4.4.1 on a small makefile; none has a fix yet.

- [ ] `undefine V` leaves V defined (`$(origin V)` says `file`).
- [ ] `.ONESHELL:` is ignored: each recipe line runs in its own shell.
- [x] Grouped targets `a b &: ; cmd` run the recipe once per target.
- [ ] `.EXTRA_PREREQS = e` is ignored.
- [ ] Archive member targets `lib.a(m.o)` are not built (`ar` never runs).
- [x] `.SECONDEXPANSION:` is ignored: `all: $$(X)` keeps `$(X)` literally,
  so `$^` reaches the shell as `$(X)` and runs X as a command.
- [ ] `target: private V = p` is not applied to the target at all.
- [ ] `$(let ...)`, `$(intcmp ...)` are unknown functions ($(file) done 2026-12-09)
  (smak warns and expands them to nothing).
- [ ] `$(error ...)` only warns; make stops there.
- [ ] `$(flavor V)` says `recursive` for a simply expanded variable.
- [x] GNU make's own test suite (tests/ in the make 4.4.1 source, ~1000
  cases) has not been run against smak; it is the obvious conformance gate.

### Elmer FEM 26.2: interpreter configure gaps (now fall back to cmake)

Found configuring Elmer FEM release-26.2 (github ElmerCSC/elmerfem) on P620A WSL,
Ubuntu 26.04, 2026-12-07, with `-DWITH_MPI=FALSE -DWITH_OpenMP=TRUE
-DWITH_ELMERGUI=FALSE -DWITH_ElmerIce=FALSE -DBLA_VENDOR=OpenBLAS`. Before the
fixes in the commit that added this entry, `cmake` (= smak-cmake.pl) exited 0
with 7 CTest targets and `make`/`make install` exited 0 too, so nothing was built
and nothing said so. The interpreter now reaches the end (345 targets, 888 tests;
real cmake: 863 tests), counts 3 configure errors, and the wrapper falls back to
real cmake, which configures it. What is left for the interpreter itself:

- [ ] **Fortran compiler not set up:** `project(Elmer Fortran C CXX)` leaves
  `CMAKE_Fortran_COMPILER` empty (Elmer's summary prints a blank "Fortran
  compiler:"), though `/usr/bin/gfortran` exists and cmake caches it. Elmer then
  stops with `message(FATAL_ERROR "Fortran compiler does not seem to support the
  PROCEDURE statement.")` (`cmake/Modules/testProcedurePointer.cmake`).
- [ ] **`try_compile` unknown** (4 uses: `cmake/Modules/testContiguous.cmake:22`,
  `testExecutecommand.cmake:11`, `testProcedurePointer.cmake:63`,
  `elmergrid/src/metis-5.1.0/GKlib/GKlibSystem.cmake:114`). The Fortran feature
  checks and "thread-local storage - not found" come from these. There is an
  internal `_try_compile` (used by `check_type_size`); the builtin could use it.
- [ ] **`get_directory_property` unknown** (`fem/src/CMakeLists.txt:94`).
- [ ] **`find_package(BLAS)` / `find_package(LAPACK)` REQUIRED not found** with
  `BLA_VENDOR=OpenBLAS` and libopenblas-dev installed; cmake's FindBLAS finds it.
- [x] **`configure_file: cannot read /Modules/DartConfiguration.tcl.in`**:
  `CMAKE_ROOT` is empty when `include(CTest)` reaches CTestTargets.cmake.
  Fixed 2026-12-12 (see "Xyce, configured fresh" below): `CMAKE_ROOT` is the
  cmake whose modules include() reads.
- [ ] **find_package module mode does not set `CMAKE_CURRENT_LIST_DIR`/`_FILE`**
  for the Find module (config mode does), so a module that includes a sibling
  through `${CMAKE_CURRENT_LIST_DIR}` resolves it against the caller.
- [ ] **Test count:** 888 tests against cmake's 863 with the same options; compare
  the lists once the above are fixed (the gaps above change which tests exist).
- **Repro:** `git clone --depth 1 -b release-26.2 https://github.com/ElmerCSC/elmerfem`,
  then `perl smak.pl -cmake-interp-only -S elmerfem -B build <options above>`;
  add `SMAK_CMAKE_DEBUG=1` for the unknown commands with their locations.

### Xyce, configured fresh (2026-12-12)

A fresh `smak -cmake` of Xyce (/usr/local/src/xyce, Release-7.10.0-229) counted
3 configure errors and fell back to real cmake, whose try_compile then failed
with smak as its make program. Fixed, test `test/test_cmake_package_helpers.sh`:

- [x] `CMAKE_ROOT` was never set: `write_basic_package_version_file(...
  COMPATIBILITY AnyNewerVersion)` found no `BasicConfigVersion-*.cmake.in`
  ("Bad COMPATIBILITY value"), `include(CPack)` no `Templates/CPack.*.txt`.
- [x] `cmake_parse_arguments` defined every keyword (as `''`); cmake leaves a
  one- or multi-value keyword that is not given undefined, options FALSE, and
  `_UNPARSED_ARGUMENTS`/`_KEYWORDS_MISSING_VALUES` undefined when empty.
  `configure_package_config_file` stopped with "INSTALL_PREFIX must be an
  absolute path" (`if(DEFINED CCF_INSTALL_PREFIX)`).
- [x] An explicit `-f FILE` in a CMake build directory was ignored (the
  metadata path was taken whatever the makefile); now only the project's own
  `Makefile`/`CMakeFiles/Makefile2` take it, and try_compile scratch projects
  (`CMakeFiles/CMakeScratch/TryCompile-*`, `CMakeFiles/CMakeTmp`) are read as
  plain makefiles (`smak -f Makefile cmTC_*/fast`, then `-f .../build.make`).
- [x] Targets by name: `smak xycecinterface` / `smak <name>/fast` had no rule
  (rules are keyed by output file). `<name>/fast` builds the targets `<name>`
  depends on too (cmake's leaves them out): fixed below.

- [x] **`<name>/fast` built the targets `<name>` links** (fixed 2026-12-13,
  test `test/test_cmake_fast_target.sh`).  Now as cmake's `$(MAKE) -f
  CMakeFiles/<name>.dir/build.make CMakeFiles/<name>.dir/build`: the
  target's objects, then the link when the output is missing or older than
  an object, `link.txt` or a linked target's output; a missing linked
  output stops it ("No rule to make target 'libbase.a', needed by
  'libmid.so'"), it is not made.  Found with it, in real-cmake trees:
  cmake >= 3.27 lists the link's depfile in DependInfo (`"" "app" "gcc"
  "./link.d"`), which SmakCMake took for an object, so every output was a
  prerequisite of itself (and OpenROAD's `bin/openroad` got a compile of no
  source as its rule); a custom command's DEPFILE entry (`"" out "custom"
  depfile`) made the same bogus compile the rule for a SWIG wrapper.  Both
  are skipped now.  A RUNTIME_OUTPUT_DIRECTORY output is keyed
  `bin/openroad`, not `src/../bin/openroad`.

- [x] **Source file properties** (fixed 2026-12-13, test
  `test/test_cmake_source_properties.sh`).  `set_source_files_properties`
  was an unknown command, `set_property(SOURCE)` stored nothing and
  `get_property(SOURCE)` read nothing.  Now all four commands (with
  `get_source_file_property`) keep a source's properties per directory as
  cmake does, `DIRECTORY`/`TARGET_DIRECTORY` naming others (a relative file
  name taken where the command is), and the interpreter writes each
  target's `build.make` object rules the way cmake 3.31 does:
  COMPILE_DEFINITIONS and INCLUDE_DIRECTORIES between `$(L_DEFINES)` and
  `$(L_INCLUDES)`, `-x c++`/`-x c` for LANGUAGE, COMPILE_FLAGS and
  COMPILE_OPTIONS after `$(L_FLAGS)`, OBJECT_DEPENDS as prerequisites;
  HEADER_FILE_ONLY sources are not compiled or linked.
  The same gap was in trees configured by real cmake: SmakCMake read only
  `flags.make`, so every source property was dropped there too.  It now
  reads each object's compile line and prerequisites from `build.make`.
  Seen on existing trees (compile commands, old vs new SmakCMake): OpenROAD's
  ABC (`.c` files with LANGUAGE CXX) was compiled as C by gcc with none of
  its definitions, 2493 objects (CXX_DEFINES only in its flags.make); 63
  SWIG wrappers lacked their `-Wno-*` options; yosys's Verilog parser lacked
  `-DYYMAXDEPTH=10000000`.  Xyce through the interpreter: all 495 compile
  commands unchanged.

- [x] **Custom commands in real-cmake trees were never run** (fixed
  2026-12-13, test `test/test_cmake_custom_commands.sh`).  SmakCMake made
  rules only for compiles and links, so an `add_custom_command` output
  (OpenROAD's `ord-tclInitVar.cc`, its SWIG `*_wrap.cxx`) had no rule: a
  tree cmake had not built once failed with "No rule to make target", and an
  edited input (`.tcl`, `.i`) left the output stale; `add_custom_target`
  targets were unknown (`smak <name>`, and ALL ones under `all`).  Now each
  rule block of a target's build.make that is not a compile, link or one of
  cmake's own becomes a smak rule, with build.make's variables put in, `$$`
  kept for the shell and the `cmake_echo_color` line shown as its message
  (COMMENT).  A DEPFILE's files (DependInfo `"" out "custom" depfile`) are
  prerequisites too: build.make leaves them to compiler_depend.make, which
  only cmake's depend step fills.  An output is keyed by its build-tree path
  and, with no recipe of its own, by its absolute path (how objects name a
  generated source).  A custom target's name makes what build.make's
  `<name>` rule names, after the targets it depends on; the ones Makefile2
  reaches from `all` are under `all`.  As cmake builds a target's custom
  outputs (its `depend` rule) and its dependency targets before compiling
  it, each object has the order-only prerequisite `<dir>/CMakeFiles/
  <t>.dir/smak-pre` (declared phony): its target's custom outputs and those
  of the targets it depends on, directly or not, custom targets included.
  Libraries stay prerequisites of the link only, so compiles still run side
  by side.  `clean` removes the custom outputs.  OpenROAD: 296 custom
  rules, 234 targets with smak-pre, no compile rule changed, `smak -n` in
  its built tree the same as before.  First tried: a sub-make per output
  (`$(MAKE) -B -f <dir>/build.make <out>`, what cmake's Makefile2 does); the
  sub-make ignored `-B` (a file only the DEPFILE names had changed), ran
  twice through the relative and absolute keys, and `smak -j4` hung.

- [x] **The -j job server's deadlock assertion exited 0** (found and fixed
  2026-12-13, test `test/test_order_only_done.sh`).  "ASSERTION FAILED:
  Deadlock detected in intermittent check: N jobs queued, N workers ready,
  but nothing running" killed the job server, and smak took the closed
  connection for the end of the build: status 0, so a script or a parent
  make took it for success.  Now a job server that goes away before it
  reports the build over is a failed build: `smak: *** job server exited
  before the build finished.  Stop.`, status 2 (the CLI's `build` says
  "Build failed" instead of "succeeded", or "timed out").
- [x] **-j: an order-only prerequisite that was neither a file nor declared
  phony never counted as done** (found and fixed 2026-12-13, same test).
  The dispatcher (Smak.pm order-only check) took one as done only when its
  file existed or, for a .PHONY target, when it had run this session; a
  target with prerequisites and no recipe that makes no file (GNU make: done
  once its prerequisites are) held every job waiting on it, and the
  deadlock assertion above followed.  So did a recipe that writes no file
  (GNU make does not ask a recipe to make its target), and cmake's
  `<t>.dir/depend` (smak takes `*/depend`, `*/all`, `*/build`, ... as
  phony, so it was never marked complete, but it is not declared phony, so
  the order-only check wanted its file).  Now a prerequisite made this
  build counts as done whether or not a file exists (`%in_progress`
  "done", or it ran as a phony).

<!-- The next four were found on 2026-12-01 by a review of xpra-tools b90ade4
     (its top Makefile now runs $(MAKE) -C xpra-view), and reproduced on
     clevo-lx with the installed smak (main 7ed4a52 code) against GNU make. -->

### Under -j a failed job of a sub-make started by the shell stops the build, although the shell goes on

- [ ] **Symptom (2026-12-01, seen while fixing the entries below):** under
  `smak -jN`, a recipe line that runs a sub-make through the shell and
  carries on after its failure (`$(MAKE) -C sub fail; echo $$?`, or
  `if ...; then $(MAKE) -C sub fail; fi; echo after`) runs the rest of the
  line, but the build still ends with "Job failed" and status 1. GNU make
  (with or without -j) and sequential smak finish with status 0.
  `$(MAKE) -C sub fail || true` is the same. `-$(MAKE) -C sub fail` is
  worse: the recipe's next line does not run and the status is 10 (the same
  before these fixes; make: next line runs, status 0).
- **Cause (a reading of the code):** the sub-make relays its jobs to the
  job master, whose failure handling stops the whole build when one fails
  (`$stop_requested`); it does not know that the shell that started the
  sub-make will go on.
- **Fix idea:** a relayed sub-make's failure should go back to its relay
  (CHILD_COMPLETE with the status) and stop only that sub-make's jobs; the
  job running the shell line then decides, as the shell does.

### A recipe line that starts with `$(MAKE)` and goes on in the shell is not run, and counts as a success — FIXED 2026-12-01

- [x] **FIXED (2026-12-01):** `has_shell_syntax` (shell operators, braces,
  redirections or backquotes outside quotes and make variable references)
  keeps such a line from `is_recursive_make` and from
  `execute_command_sequential`'s in-process sub-make (which took
  `fail || { ...; }` for the goal), so the shell runs it, as with make.
  Test: `test/test_submake_shell_line.sh`.
- **Symptom:** a line such as `$(MAKE) -C sub fail || exit 1`, or
  `@$(MAKE) -C sub fail || { echo failed; exit 1; }`: sequential smak echoes
  it (when it has no `@`) and goes on to the next line without running the
  sub-make at all, and the build ends with status 0. GNU make runs the
  sub-make, sees it fail, runs the rest of the line and stops. `smak -j4`
  stopped as make does.
- **Repro:**
  ```
  # Makefile
  all:
  	@$(MAKE) -C sub fail || { echo "(failed)"; exit 1; }
  	@echo NEXT
  # sub/Makefile
  fail:
  	@touch ../ran; exit 1
  ```
  `smak`: prints `NEXT`, status 0, and `ran` is not made. make: `ran`
  made, `(failed)`, status 2.
- **Cause (a reading of the code):** `is_recursive_make` (Smak.pm:731)
  takes any line that starts with a make command and has `-C` or `-f`
  anywhere for a recursive make, whatever follows it, and
  `is_builtin_command` (Smak.pm:773) then keeps it from the shell: smak
  handles `make -C sub fail || { ... }` itself, the shell operators as part
  of the make command.
- **Workaround:** do not start such a line with `$(MAKE)`:
  `@if true; then $(MAKE) -C sub fail || { ...; }; fi` (xpra-tools'
  Makefile does this).
- **Fix idea:** a line with shell operators after the make command (`||`,
  `&&`, `;`, `|`, `{`, redirections, backquotes) is not a plain recursive
  make: `is_recursive_make` should refuse it, so that it goes to the shell
  as with make.

### Under -j the next recipe line runs after a line that ran `$(MAKE)` failed — FIXED 2026-12-01

- [x] **FIXED (2026-12-01):** `is_builtin_command` took `true && $(MAKE) -C sub
  fail` for a builtin (its first word is `true`), so the recipe was not sent
  to the job master whole: that line was submitted alone and the next one
  (`@echo NEXT`, a builtin) ran in the parent at once. A line with shell
  syntax is not a builtin any more (`execute_builtin` refused it anyway).
  The `if ...; then $(MAKE) ...; fi` form seen in xpra-tools is in the test
  too (it passed before and after). Test: `test/test_submake_shell_line.sh`.
- **Symptom:** with `smak -jN`, when a recipe line that runs `$(MAKE)`
  fails, the failure is reported ("Job failed: all (exit 1)") but the
  recipe's next line still runs; the build ends with status 1. GNU make
  (with or without -j) and sequential smak stop at the failed line. The
  reverse of the entry still open under "Failures in recipes" below (under
  -j a `$(MAKE)` line is started although an earlier line failed).
- **Repro:**
  ```
  # Makefile
  all:
  	@true && $(MAKE) -C sub fail
  	@echo NEXT
  # sub/Makefile
  fail:
  	@exit 1
  ```
  `smak -j4` prints the failure, then `NEXT`, status 1; make, make -j4 and
  smak stop before `NEXT`.
- **Also seen:** xpra-tools' top Makefile at b90ade4 with its xpra-view
  check moved from its prerequisite `xpra-view-installable` back into the
  `install` recipe (`@if [ "$(XPRA_VIEW)" != no ]; then $(MAKE) -C xpra-view
  installable; fi`, then the dependency check): under `smak -j4` a failed
  check went on to the dependency check, every time, and with a terminal
  and a missing dependency waited for ever at its prompt (a smak-server and
  its workers were left). A two-line Makefile of that form (the `if`, the
  sub-make failing slowly, on its second recipe line) stops, so what
  triggers it there is not known.
- **Workaround:** put the check in a prerequisite (xpra-tools does): a
  failed prerequisite stops the target under smak -j too. `@if true; then
  $(MAKE) -C sub fail || { echo failed >&2; exit 1; }; fi` also stopped
  under `smak -j4`.

### A line that starts with `$(MAKE)`: "make" becomes "smak" in its arguments; under -j a variable given there arrives empty — FIXED 2026-12-01

- [x] **FIXED (2026-12-01):** only the command word is rewritten (at the start
  of the line or after `&&`/`;`). Under -j the line went to
  `execute_command_sequential`, whose forked child took `show P=abc` all as
  goals; it now splits it with `parse_make_command` and sets the variables
  before parsing the sub-makefile (with no goal left it builds the default
  goal). Test: `test/test_submake_shell_line.sh`.
- **Symptom:** on a recipe line that starts with `$(MAKE)`, sequential
  smak rewrites the word `make` everywhere on the line, in the arguments
  too: a value `/p/review-make-x/q` reaches the sub-make as
  `/p/review-smak-x/q`. Under `smak -j2` a variable given on that line
  arrives empty. A variable given to the top smak on its command line
  arrives in both, and a line that does not start with `$(MAKE)`
  (`@true && $(MAKE) ...`) passes the value as it is, with or without -j.
- **Repro:**
  ```
  # Makefile
  P = /p/review-make-x/q
  all:
  	$(MAKE) -C sub show P=$(P)
  # sub/Makefile
  show:
  	@echo "P=[$(P)] Q=[$(Q)]"
  ```
  `make Q=c` and `make -j2 Q=c`: `P=[/p/review-make-x/q] Q=[c]`;
  `smak Q=c`: `P=[/p/review-smak-x/q] Q=[c]`; `smak -j2 Q=c`:
  `P=[] Q=[c]`.
- **Cause (the first half, a reading of the code):** Smak.pm:7623,
  `$normalized_cmd =~ s/\bmake\b/smak/g;`, meant for the command word only.
  The -j half has not been looked into.
- **Fix idea:** rewrite only the command word at the start of the line (the
  expansion of `$(MAKE)`).

### `$(abspath)` of a path whose directory does not exist is left relative, and not normalised — FIXED 2026-12-01

- [x] **FIXED (2026-12-01):** `text_abspath` does it on the text against
  `$(CURDIR)`, as make does; symbolic links are not resolved. Test:
  `test/test_abspath_force_submake.sh`.
- **Symptom:** `$(abspath nothere/b)` is `nothere/b`, and
  `$(abspath ./x/../y)` is `./x/../y`, when `nothere` and `x` do not exist;
  GNU make gives `$(CURDIR)/nothere/b` and `$(CURDIR)/y`. `$(abspath .)` is
  right. So `$(abspath $(DESTDIR))` for a staging directory not made yet
  stays relative.
- **Repro:** `printf 'all:\n\t@echo "[$(abspath nothere/b)] [$(abspath ./x/../y)]"\n' > Makefile; smak`
- **Cause:** Smak.pm:2565, `abs_path($path) // $path`: Cwd::abs_path needs
  the path's directory to exist, and it resolves symbolic links, which GNU
  make's abspath does not (that is realpath's job).
- **Fix idea:** do it on the text, as make does: put `$(CURDIR)/` before a
  relative path, then take out `.` and `..` components and repeated
  slashes, without asking the file system.

### `FORCE:` with no recipe is dropped in a sub-make under -j: a write-if-changed header is never remade — FIXED 2026-12-01

- [x] **FIXED (2026-12-01):** the relay sends a new `ALWAYS` flag for a target
  with a missing recipe-less prerequisite; the job master always runs it
  (as for PHONY), and its dependents are rebuilt only when it changed (they
  are rechecked by time after it ran: `recheck_after_deps`). The `@:`
  workaround in TightVNC and xpra-view is no longer needed but does no harm.
  Test: `test/test_abspath_force_submake.sh`.
- **Symptom (clevo-lx, 2026-11-27):** TightVNC's `hw/vnc/Makefile` has
  `buildid.h: FORCE`, whose recipe writes the header only when its contents
  change (the release and the commit), and `FORCE:` with no recipe. GNU make
  (with or without -j) and sequential smak run that recipe on every build.
  `smak -jN` (any N, -j1 too) never runs it when hw/vnc is reached as a
  sub-make (vnc_unixsrc -> Xvnc -> programs -> Xserver -> hw/vnc), so a new
  commit or a release bump never reaches init.o and xpra.o. Run at the top
  level, `smak -j` does run it.
- **Repro** (`value` holds what the header gets):
  ```
  # Makefile
  all:
  	$(MAKE) -C sub all
  # sub/Makefile
  all: prog
  prog: obj.o
  	cp obj.o prog
  obj.o: out.h
  	cp out.h obj.o
  out.h: FORCE
  	@cat ../value > out.h.new; if cmp -s out.h.new out.h; then rm -f out.h.new; else mv -f out.h.new out.h; fi
  FORCE:
  ```
  `echo one > value; smak -j8; echo two > value; smak -j8`: sub/prog still
  says one (GNU make -j8: two).
- **Cause (a review agent's reading, matching the code):** Smak.pm:1932,
  `@deps = grep { -e $_ || !is_empty_explicit_target($_) } @deps;`, drops the
  missing empty-rule prerequisite in the sub-make's capture; the job master
  then judges out.h by timestamps alone, finds no prerequisites, and skips it.
  `.PHONY: FORCE` alone, and `FORCE: ;`, do not help.
- **Workaround (TightVNC hw/vnc/Makefile, xpra-view/Makefile):** give FORCE a
  command, `FORCE:` then a tab and `@:`. Then make, make -j8, smak and
  smak -j8 all remake out.h every time and rebuild obj.o only when it changed.
- **Fix idea:** a relayed missing empty-rule prerequisite should make its
  dependent's recipe always run, with that target's own dependents then judged
  by times. Not the PHONY flag: relayed phony prerequisites count as always
  newer, so obj.o would be rebuilt on every run.

<!-- Entries below marked "smak-buildtest" were found by building GitHub
     projects in containers (buildtest/README.md), 2026-09-27, Ubuntu 24.04. -->

### nvc: parallel build races two sv2vhdl packages against STD.STANDARD (undeclared prerequisite)

- [ ] **Symptom (clevo-lx, 2026-11-23):** a fresh out-of-tree nvc build
  (`~/nvc-arena-build`, nvc master 181febcbf, `configure --disable-maintainer-mode
  CFLAGS="-O2 -g -fPIC"`) with `make -j16` (GNU make 4.4.1) failed:
  ```
    NVC      lib/sv2vhdl/SV2VHDL.LOGIC3DW_PKG
    NVC      lib/sv2vhdl/SV2VHDL.FUSE_PKG
  ** Warning: directory lib/sv2vhdl already exists and is not an NVC library
  ** Fatal: cannot find STD.STANDARD package
  make[1]: *** [Makefile:6960: lib/sv2vhdl/SV2VHDL.FUSE_PKG] Error 1
  make[1]: *** [Makefile:6955: lib/sv2vhdl/SV2VHDL.LOGIC3DW_PKG] Error 1
  ```
  Re-running `make` (serial) finished the build.
- **Cause (in nvc's makefile, not in the make program):** in
  `lib/sv2vhdl/Makemodule.am` the rules for `SV2VHDL.LOGIC3DW_PKG` and
  `SV2VHDL.FUSE_PKG` have only their source and the order-only `| $(DRIVER)`.
  They have no prerequisite on `lib/std.08/STD.STANDARD` or on any ieee or
  sv2vhdl library unit. The other 35 sv2vhdl packages declare one; `ARENA_PKG`
  depends on `lib/std.08/STD.STANDARD` directly. So under `-j` the two
  packages can be analysed before the std library exists.
- **Not yet tried with smak:** this was GNU make. smak builds the same tree, so
  it should hit the same race whenever it schedules those two packages early.
- **How the bad rule shows itself (strace of the FUSE_PKG recipe,
  `nvc --std=2040 -L lib/ --work=lib/sv2vhdl -a .../fuse_pkg.vhd`, clevo-lx
  2026-11-23):**
  - *When the build succeeds* (the timing was lucky), the job opens other
    rules' outputs by name:
    ```
    openat(".../lib/std.08/STD.STANDARD", O_RDONLY)
    openat(".../lib/ieee.08/IEEE.STD_LOGIC_1164", O_RDONLY)
    openat(".../lib/std.08/STD.TEXTIO", O_RDONLY)
    ```
    None of those files is among the target's prerequisites, direct or
    indirect. This shows on every build, even when nothing fails.
  - *When it fails*, there is no failed open of `lib/std.08/...`: nvc lists
    the `lib/` directory (`openat("lib/", O_DIRECTORY)` + `getdents64`),
    doesn't see `std.08` and stops with `cannot find STD.STANDARD package` /
    `required library STD not found`. The only trace is a directory listing.
- **Wanted from smak:**
  1. **Undeclared-input check (main request):** record each job's file
     opens per process (FUSE layer, LD_PRELOAD or ptrace; inotify can't tell
     which process opened a file). Warn when a job reads a file that another
     rule in the graph produces and that rule is not among the job's
     prerequisites, direct or indirect: "SV2VHDL.FUSE_PKG read
     lib/std.08/STD.STANDARD (made by lib/std.08/STD.STANDARD's rule), not a
     prerequisite". This works on successful builds, so the rule gets fixed
     before it ever races. Possibly also order the job after that rule on
     the next run.
  2. **When a job fails:**
     - (a) match its stderr against the names of targets not yet built
       (`STD.STANDARD` -> `lib/std.08/STD.STANDARD`) and say "may need
       <target>, which wasn't built yet";
     - (b) optionally treat "listed a directory that a pending or running
       job writes into" as a possible dependency. This is noisier.
     A job that fails like this could be retried once its suspected input
     has been built.
  3. **Lint (heuristic):** among rules with the same recipe shape in the
     same target directory, point out the ones that lack the kind of
     prerequisite the rest have. Here, 35 of the 37
     `lib/sv2vhdl/SV2VHDL.*` rules depend on a library unit and these two
     have none.
  4. A regression test: a two-rule makefile where B reads A's output without
     declaring it. The check in (1) must warn without `-j`, and (2) must
     explain the failure with `-j`.
  (GNU make 4.4's `--shuffle` makes the failure reproducible, but it doesn't
  say which rule is wrong.)
- **Repro:** `mkdir /tmp/nb && cd /tmp/nb && /usr/local/src/nvc/configure
  --disable-maintainer-mode && smak -j16` (or `make -j16`). It is timing
  dependent; `rm -rf lib/std.08 lib/sv2vhdl/SV2VHDL.FUSE_PKG*
  lib/sv2vhdl/SV2VHDL.LOGIC3DW_PKG*` and rebuild to retry.
- **nvc side fixed 2026-12-17** (nvc 42a95e2b2, found on P620A): FUSE_PKG,
  LOGIC3DW_PKG, LOGIC3D_TYPES_PKG (math_real), SV_BUFIF0 and SV_PULLUP now
  name every package they use; a fresh `make -j20 everything` passes (it
  failed at LOGIC3DW_PKG before).  The smak checks wanted above are still open.
- **Fix on the nvc side** (as first proposed): both packages use ieee, so add to the
  dependency block of `lib/sv2vhdl/Makemodule.am`:
  `lib/sv2vhdl/SV2VHDL.FUSE_PKG: lib/ieee.08/IEEE.STD_LOGIC_1164` and
  `lib/sv2vhdl/SV2VHDL.LOGIC3DW_PKG: lib/ieee.08/IEEE.STD_LOGIC_1164
  lib/ieee.08/IEEE.NUMERIC_STD`.

### GNU make gaps found building TightVNC's Unix tree — FIXED 2026-11-26

TightVNC 1.3.10 `vnc_unixsrc` with Debian's hand-written GNU makefiles,
built as `smak -C libvncauth && smak -C Xvnc`. GNU make 4.4.1 was right in
every case; smak exited 0 in most of them.

- [x] **Substitution reference in a rule line.** `OBJS = $(SRCS:.c=.o)` and
  `lib.a: $(OBJS)` gave lib.a no prerequisites and an empty `$^`: nothing
  compiled, an empty archive, exit 0. The parse-time `$MV{...}` loops looked
  `SRCS:.c=.o` up as a variable name; `$(OBJS): defs.h` at the start of a line
  was split at the colon inside the reference. Fix: `mv_ref_value`, and the
  line-start variable goes back in make syntax. Test `test_subst_ref_prereqs.sh`.
- [x] **Environment variables were not make variables.** `$(HOME)` was empty;
  sub-makes lost the CFLAGS the build was started with. Fix:
  `import_environment` (after the defaults, before the makefile); the parse
  cache holds a digest of the environment and not its values. Test
  `test_env_vars.sh`.
- [x] **`export` did nothing.** `export LN = ln -snf` / `export DEFS = ...` in
  Xvnc/Makefile never reached the sub-makes. Fix: `apply_exports` (also
  `export A B`, `unexport`, and environment variables a makefile changes);
  under a job server the relay sends them (CHILD_ENV) and the job-master
  passes them to its forks and to the workers per task (TASKENV). Test
  `test_export_submake.sh`.
- [x] **MAKECMDGOALS was never set.** `MAKECMDGOALS ?= all` with
  `$(SUBDIRS): ; $(MAKE) -C $@ $(MAKECMDGOALS)`: `smak clean` ran `all` in the
  subdirectories. Test `test_makecmdgoals.sh`.
- [x] **Default goal from an included makefile.** cfb16/Makefile includes the
  file that has `all:`; smak made the first target of cfb16/Makefile itself.
  Test `test_include_default_goal.sh`.
- [x] **Built-in `rm -f` left dangling symbolic links** (`-e` follows the
  link). Test `test_rm_dangling_symlink.sh`.
- **Result (clevo-lx, 20 threads):** `smak -j16` 9.3 s, `make` 42.0 s,
  `make -j16` 7.1 s, sequential `smak` 44.4 s. Same 487 objects and 16
  archives as make, same archive members and section sizes; `Xvnc -version`
  runs; a second run compiles nothing and runs the commands make's second run
  does; `smak -C Xvnc clean` leaves the tree make's clean leaves.

### Failures in recipes: a hang under -j, `exit 0` taken for an error — FIXED 2026-11-26

Found when TightVNC's top Makefile got a check that fails on purpose (a
header is missing), `smak -j16` never came back, and `smak clean` failed
where `make clean` did not. All three were there before the fixes above.

- [x] **`smak -j` never finished when a job failed while a sub-make was on
  its way.**
  ```
  all: a b
  chk: ; @exit 1
  a: chk ; $(MAKE) -C $@ all
  b: ; $(MAKE) -C $@ all
  ```
  with any `a/Makefile`, `b/Makefile`. The failure of `chk` stops the build:
  the job-master clears its queue and `fail_all_child_relays` tells the
  sub-makes connected at that moment. The one for `b`, forked just before,
  connects after it and submits its jobs; `dispatch_jobs` returns at once
  when stopped, nobody answers, and the relay, the smak that forked it and
  the job-master wait for ever (`queued=1 ... builtin_forks=1` under
  SMAK_DEBUG). With `@false` as the failing command it did not happen: that
  is run in-process before anything is forked. Fix: a relay whose
  `CHILD_DONE` arrives after the stop gets `CHILD_COMPLETE <status>` and its
  jobs leave the queue. Test `test_fail_while_submake.sh`.
- [x] **Sequential: a recipe that calls `exit 0` was "Error 1".** Commands
  run as `{ command; } 2>&1; echo EXIT_STATUS=$?`; `exit` leaves the shell
  before the echo, and with no status line the code assumed a failure. In
  the path for commands that follow a recursive make it assumed success
  instead, so `exit 3` passed. Fix: `marker_missing_status`, the shell's
  own status. Test `test_recipe_exit.sh`.
- [x] **Under -j: `exit 1` was run as a program** ("Cannot exec 'exit'",
  status 127): the worker's list of shell builtins had `cd`, `export`,
  `source` and no others. Now also `exit`, `:`, `. file`, `eval`, `exec`,
  `set`, `unset`, `shift`, `read`, `trap`, `umask`, `ulimit`, `wait` and the
  rest that are not programs as well. Same test.
- [ ] **Still open: under -j a `$(MAKE)` line is started although an earlier
  line of the same recipe failed.**
  `a: ; @false` / `<tab>$(MAKE) -C $@ all` prints the sub-make's command and
  starts it; the build then fails as it should (it used to hang, see
  above), but make would not have started the sub-make at all.

### A phony prerequisite shared by several goals runs once per goal

- [ ] **Symptom (found 2026-11-26, TightVNC):** with several goals on the
  command line, a .PHONY prerequisite they share has its recipe run for each
  goal; make runs it once per invocation. With TightVNC's layout
  (`all clean: $(SUBDIRS)`, `$(SUBDIRS): ; $(MAKE) -C $@ $(MAKECMDGOALS)`) a
  sequential `smak all clean` runs every `$(MAKE) -C dir all clean` twice
  (`smak -j4` ran them once there).
- **Repro:** `printf 'all clean: sub\nsub:\n\t@echo sub\n.PHONY: all clean sub\n' > Makefile; smak all clean`
  prints `sub` twice, with -j2 as well (make: once).

### `$^` of an explicit rule keeps vpath prerequisites unresolved under -j

- [ ] **Symptom (found 2026-11-26):** for a target with an explicit or
  static pattern rule, `$<` is the file found through vpath but `$^` has the
  name as written, under -j only (the sequential build resolves both).
- **Repro:** `mkdir -p sub/src; touch sub/src/v.c;`
  `printf 'vpath %%.c sub/src\nv.o: %%.o: %%.c\n\t@echo "$< ($^)"\n' > Makefile; smak -j2`
  prints `sub/src/v.c (v.c)`; make and sequential smak print
  `sub/src/v.c (sub/src/v.c)`.

### Variable features not implemented (seen while fixing the TightVNC gaps)

None of these is needed by TightVNC; each expands to nothing or is ignored
without a message.

- [ ] `.DEFAULT_GOAL := b` is ignored (the first target stays the default).
- [ ] Computed variable names: `X = foo`, `foo_OBJS = a.o`, `$($(X)_OBJS)` is
  empty.
- [ ] Substitution reference in braces: `${SRCS:.c=.o}` is passed to the
  shell unexpanded ("Bad substitution"); `$(SRCS:.c=.o)` works.
- [ ] Bare `export` / `.EXPORT_ALL_VARIABLES` (export everything) export
  nothing. (Target-specific `target: export VAR = v`: fixed 2026-12-07.)
- [ ] Exported values are expanded once per makefile, when it has been read,
  not for every recipe line as in make (differs only for values with side
  effects; target-specific values are applied per recipe since 2026-12-07).

### CMake interpreter: configure never re-runs; Xyce feature option evaluated differently from cmake — FIXED 2026-10-10

- [x] **Symptom (xyce-build, 2026-10-10):** `/usr/local/src/xyce-build` was configured
  by the smak interpreter on 2026-07-08 (its `CMakeCache.txt`, `Makefile`,
  `src/Xyce_config.h` all carry that date). Every later `smak` there (pulls on
  2026-10-03 moved xyce to 7cd78110, 472 objects recompiled, library relinked
  2026-10-04) reused the July configure output. Real cmake re-runs the configure
  step whenever a listed CMake input (`CMakeLists.txt`, `cmake/*.cmake`,
  `*.h.cmake`, `*.in`) is newer than the generated files; the interpreter has no
  such check, so `configure_file()` outputs go stale silently. Two visible
  effects on the regression harness: `Xyce -v` banners
  `DEVELOPMENT-202607082310-()` (the `Xyce_VERSION_EXTRA` date stamp is from
  July), and see the next point.
- [x] **Symptom 2:** the interpreter's `Xyce_config.h` has
  `/* #undef Xyce_NEURON_MODELS */`; a real cmake configure of the same tree
  (P620A, cmake 3.28, 2026-10-10) has `#define Xyce_NEURON_MODELS`. 21
  Xyce_Regression tests (NEURON/*, Certification_Tests/BUG_647_SON/neuron_lv*)
  fail on the smak-built Xyce only because the neuron devices are compiled
  out. The option is set in `cmake/feature_modes.cmake`:
  `if ((Xyce_NEURON_MODELS OR NOT DEFINED Xyce_NEURON_MODELS) AND EXISTS
  "${Xyce_NEURON_MODELS_DIR}") set(Xyce_NEURON_MODELS TRUE CACHE BOOL ...)`,
  then `#cmakedefine Xyce_NEURON_MODELS` in `src/Xyce_config.h.cmake`.
  Hypothesis: one of `NOT DEFINED <unset var>` inside a compound `if`,
  `EXISTS` on a `${PROJECT_SOURCE_DIR}`-relative CACHE STRING, or
  `#cmakedefine` of a CACHE BOOL set in an included `.cmake` file evaluates
  false in the interpreter (or it did in the July version of SmakCMakeInterp.pm
  and the configure was never re-run since; symptom 1 hides which).
- **Repro:** `mkdir /tmp/xb && cd /tmp/xb && smak-cmake /usr/local/src/xyce`
  (interp mode, no real cmake) then `grep NEURON src/Xyce_config.h`; compare
  with `SMAK_CMAKE_REAL=1`. For symptom 1: touch `xyce/CMakeLists.txt`, run
  `smak`, check that `src/Xyce_config.h` is regenerated.
- **Workaround used:** none on clevo (the regression reference there carries
  the 21 NEURON fails as a known config gap); P620A used real cmake.
- **Wanted:** (1) reconfigure when any CMake input read by the last configure is
  newer than the interpreter's cache (record the input list + mtimes in the
  cache signature, like `cache_signature` does for Smak*.pm); (2) fix the
  option evaluation so interp and cmake agree on `Xyce_config.h`.
- **Fixed:** (1) the interpreter records every file a configure reads (CMake
  scripts and modules, configure_file templates, file(READ|STRINGS) inputs,
  -C cache files) and the -D defines in `CMakeFiles/smak-interp.inputs`;
  `smak` in that build directory re-runs the configure when any of them is
  newer. (2) Not an option-evaluation bug in today's interpreter: with
  xyce 7cd78110's own `cmake/feature_modes.cmake` it defines
  Xyce_NEURON_MODELS as cmake does. The July interpreter left
  `${PROJECT_SOURCE_DIR}` empty (it printed `/src/DeviceModelPKG/...`), so
  `Xyce_NEURON_MODELS_DIR` was `/src/DeviceModelPKG/NeuronModels`, EXISTS
  failed and the option was FALSE (project() setting PROJECT_* was fixed in
  September). Both values are CACHE entries in that build's CMakeCache.txt,
  so an existing build directory keeps them across a re-run, as with cmake:
  configure it afresh (remove CMakeCache.txt) once. Tests:
  test_cmake_interp_modules.

### Recursive `$(shell ...)` variable in a prerequisite: rebuild every time / dep `'`
- [x] **FIXED (2026-09-27):** `needs_rebuild` now expands prerequisites with
  `expand_vars(format_output(...))` like `build_target`. The job-master's
  `$MV`-only loops call the new `expand_dep_text`, which runs `expand_vars`
  when a function call is left. Test: `test/test_shell_var_prereq.sh`.
- **Symptom (smak-buildtest, dnsmasq):** a second sequential `smak` recompiled
  all 43 objects. `smak -jN` on the sub-make failed with
  `Job 'x.o' FAILED: dependency ''' cannot be built`.
- **Cause:** dnsmasq names its flags stamp
  `copts_conf = .copts_$(sum)` with
  `sum?=$(shell echo ... | ( md5sum 2>/dev/null || md5 ) | cut -f 1 -d ' ')`.
  `needs_rebuild` and the job-master replaced only `$MV{VAR}` references, then
  split the unexpanded `$(shell ...)` text on spaces into words like `'`.
  `:=` variables were not affected.

### Implicit-rule source ignored when the target has recipe-less prerequisites
- [x] **FIXED (2026-09-27):** `needs_rebuild` adds the source of the suffix or
  pattern rule that builds the target (`implicit_rule_prereqs`). The
  job-master puts the suffix-rule source first so it becomes `$<`. Test:
  `test/test_implicit_source_stale.sh`.
- **Symptom:** with `a.o: a.h` plus `.c.o:` or `%.o: %.c`, touching `a.c` did
  not rebuild `a.o`, sequentially or with `-j`. Under `-j` with the suffix rule
  the recipe ran `cc -c a.h`, creating `a.h.gch` and failing. GNU make treats
  `a.c` as a prerequisite and as `$<`. dnsmasq has this shape
  (`$(objs): $(copts_conf) $(hdrs)` plus `.c.o:`).

### Command-line variables not passed to sub-makes (dnsmasq `COPTS` lost)
- [x] **FIXED (2026-09-27):** smak.pl now reads inherited variables from the
  `MAKEFLAGS` part after `--` and exports all command-line variables there in
  GNU make's format (`-- VAR=val\ with\ spaces`). The sub-make's own
  arguments still win, and it interoperates with GNU make either way. Test:
  `test/test_cmdline_var_submake.sh`.
- **Symptom (smak-buildtest, dnsmasq-full):**
  `smak COPTS='-DHAVE_DNSSEC -DHAVE_DBUS ...'` compiled every object without
  those `-D` flags and linked without their libraries. It exited 0 with a
  binary lacking the requested features. This always happened under `-j`, and
  sequentially whenever the sub-make ran through the shell, as dnsmasq's
  backtick `build_cflags` makes it. With the fix the binary is byte-identical
  to make's.

### smak-attach dies when TERM is unset
- [x] **FIXED (2026-09-27):** default `TERM=dumb` before `Term::ReadLine->new`.
- **Symptom:** in containers, cron or CI, `smak-attach -pid N` died with
  `TERM not set at .../Term/Cap.pm` before connecting. `smak -cli` was fine.

### smak-attach: bare `build` does not build the default goal
- [x] **FIXED (2026-09-28):** the attached CLI asks the job server
  (`DEFAULT_TARGET`) when it has no parsed makefile. Test:
  `test/test_server_reuse.sh`.
- **Symptom (smak-buildtest, every project):** in `smak-attach`, `build` with
  no target printed `No default target found.` and exited 0.

### `reconnect` rc option is a no-op; detached servers pile up
- [x] **FIXED (2026-09-28):** with `set reconnect = 1`, start_job_server
  connects to the server named by `.smak.connect` instead of forking a new
  one, and detaches from it afterwards rather than shutting it down. A server
  serving a later client (reconnect or `smak-attach`) forwards its own output
  to that client, and a detached server drops the stdio of the session that
  started it, so `$(smak -cli ...)` captures no longer hang. Test:
  `test/test_server_reuse.sh`.
- **Symptom:** the old master port was stored but never used, so every
  `smak -cli` started another job server and each `detach` left one more.
- **Also fixed:** a job-master shutting down normally left `.smak.connect`
  pointing at its deleted port file (regression runs left one in
  `projects/nvc`); it now removes the link if it still points at itself, and
  a starting job server deletes port files of job-masters that are gone.

### Only `Makefile` is searched, not `GNUmakefile` / `makefile`
- [x] **FIXED (2026-09-28):** GNU make's order `GNUmakefile`, `makefile`,
  `Makefile`, also for `-C` sub-makes. Test: `test/test_gnu_make_compat.sh`.
- **Symptom (smak-buildtest, lua):** `Cannot open Makefile`.

### GNU make options smak rejects: `--no-print-directory`
- [x] **FIXED (2026-09-28):** `-w`, `--print-directory`,
  `--no-print-directory`, `-r`, `-R`, `--warn-undefined-variables`,
  `--no-silent`, `-l`, `-O` and `--jobserver-auth` are accepted and ignored;
  `--no-keep-going`/`--stop` turn `-k` off. (No `-S`: Getopt::Long is
  case-insensitive, so it would shadow `-s`.) Test: `test/test_gnu_make_compat.sh`.
- **Symptom (smak-buildtest, lz4):** `Unknown option: no-print-directory`.

### `+` recipe prefix not stripped
- [x] **FIXED (2026-09-28):** `+` is stripped wherever `@` and `-` are, and
  `+@`/`-+@` lines count as silent. Test: `test/test_gnu_make_compat.sh`.
- **Symptom (smak-buildtest, redis, zstd):** `+@cmd` ran literally; sequential
  exited 0 having built nothing, `-j` failed with `Cannot exec '+@...'`.

### Inline recipe `target: ; command` is ignored
- [x] **FIXED (2026-09-28):** text after the first `;` outside `$(...)` and
  quotes is the first recipe line (`split_inline_recipe`); target-specific
  variable lines are left alone. Test: `test/test_gnu_make_compat.sh`.

### `VAR != command` shell assignment yields an empty value
- [x] **FIXED (2026-09-28):** `!=` runs the expanded command and assigns its
  output (newlines to spaces); `::=` is treated as `:=`. Test:
  `test/test_gnu_make_compat.sh`. Remaining difference: GNU make re-expands a
  bare `$X` in the result (`$HOME` -> `$H` + `OME`); smak leaves one-letter
  `$X` references in values alone.

### Recipe output of `-C` sub-makes is lost under `-j`
- [x] **FIXED (2026-09-28):** three causes. The job-master's builtin `echo`
  returned "not handled" for text with shell metacharacters and the caller
  treated that as success, so the command never ran; declined builtins now
  go to a worker. `stop_job_server` took the first queued line as the
  shutdown ack and dropped `OUTPUT` lines still in flight; it now reads until
  `SHUTDOWN_ACK`. And the client dropped all `OUTPUT` under `-s`, which only
  means "don't echo commands". Tests: `test/test_gnu_make_compat.sh`,
  `test/test_recipe_shell_semantics.sh`.
- **Also fixed:** the `-j` builtin path split recipe lines on `;`/`&&` inside
  quotes (`echo "a;b"`), ran later parts inline before earlier dispatched
  ones, and turned line breaks into `;` (so a failing line no longer stopped
  the recipe); the progress-spinner clear (`\r  \r`) was written even when
  stderr is not a terminal, garbling logs.

### `smak -j4` hangs after a failed job (jq)
- [x] **FIXED (2026-09-28):**
  1. `if ...; then ...; fi | sed > $@` lines are kept whole (shell keywords);
     the worker's builtins decline anything with shell syntax (its `mkdir`
     had created a directory named `src && if test -x .`), `rm` expands globs,
     `mkdir`/`touch` take several arguments.
  2. The layered scheduler waited for a running job that was itself a
     recursive `$(MAKE)` wrapped in shell (automake `all-recursive`), while
     that job waited for the jobs its child smak submitted. Jobs that run a
     sub-make no longer hold back later layers (`runs_sub_make`).
  3. Lines that set or use shell variables (automake depcomp
     `depbase=...; ... $depbase.Tpo && mv $depbase.Tpo ...`) are no longer
     split on `&&` for the worker, and the depbase rewrite only applies to
     automake's exact form.
  4. A recipe that does not create its target (e.g. `inner:` writing
     `inner.txt`) no longer fails with "output file not found".
  jq now builds with `smak -j4` and a following `make` finds nothing to do.
  Test: `test/test_recipe_shell_semantics.sh`.

### `-j`: subdir objects of a non-recursive makefile compiled in the wrong directory
- [x] **FIXED (2026-09-28):** the real cause was `${LIBOBJDIR}x.o` from
  `LIBOBJS`: the job-master expanded only `$(...)` in dependency words, so the
  brace form stayed literal, the target matched no makefile rule and the
  builtin `%.o: %.c` rule (without tmux's `-I.`) was used. `expand_dep_text`
  now expands `${VAR}` too. tmux builds with `smak -j4`.

### Server (CLI) mode splits automake's multi-line compile recipe
- [x] **FIXED (2026-09-28):** same fix as item 3 of the jq entry above.

### End-of-line comments kept in variable values; `$?` unsupported (lua)
- [x] **FIXED (2026-09-28):** found by smak-buildtest on lua.
  - `X = a # comment` kept `# comment` in the value (only whole-line
    comments were skipped); `\#` was not unescaped. Non-recipe lines now
    lose everything from the first unescaped `#` (`strip_make_comment`).
  - Outside recipes, backslash-newline and the surrounding whitespace now
    collapse to one space (lua's `CWARNSCPP= \ <tab>-Wa \ ... # comment`
    passed `#` and tabs to gcc: "#: linker input file not found").
  - `$?` (prerequisites newer than the target) was passed to the shell,
    which expanded it to the last exit status (`ar rc liblua.a 0`). It is now
    an automatic variable; under -j, where recipes are expanded when queued,
    it also includes prerequisites still being built.
  - The "phony target 'all' exists as a file" warning (GNU make says
    nothing) only shows with SMAK_DEBUG / -v.
  Tests: `test/test_gnu_make_compat.sh`.

### Parse cache reused after smak itself changed
- [x] **FIXED (2026-09-28):** the state cache was validated only against the
  makefiles' mtime/size and a hand-bumped `CACHE_VERSION`, so a newer smak
  loaded rules parsed by an older one (seen as a deadlock on an inline-recipe
  makefile first parsed by the old parser). The cache version is now
  `CACHE_VERSION` plus the mtime/size of Smak.pm, SmakCMake.pm and
  SmakCMakeInterp.pm (`cache_signature`).

### Generated rules: define/call/eval, lazy `$(if)`, `$(foreach)` (lz4)
- [x] **FIXED (2026-09-28):** found by smak-buildtest on lz4, whose
  `build/make/multiconf.make` makes its rules with
  `$(foreach O,$(C_OBJS),$(eval $(call addTargetCObject,$(O))))`.
  - `define`/`endef` (comments after them, override/export, nesting),
    `$(call)` with `$(0)..$(n)`, `$(eval)`, `$(value)`, `$(origin)`,
    `$(flavor)`, and bare `$(...)` lines evaluated for their side effects.
  - `$$` stays escaped until a recipe reaches the shell (`$$(cmd)` was run
    as a make function).
  - `$(if)`, `$(and)`, `$(or)` expanded all their arguments, so
    `$$(if $$(filter 2,$$(V)),$$(info $$(call ...)))` printed every template.
  - `$(foreach)` joined its results with no space: `../lib/xxhash.c./bench.c`
    lost xxhash.o from lz4's object list.
  - A parse loaded from the cache skipped `$(info)`/`$(warning)`; makefiles
    that print while parsing are no longer cached.
  - A tab-indented `VAR = value` before any rule is an assignment, not a
    recipe line.
  Tests: `test/test_make_functions.sh`.

### Prerequisites expanded late; order-only pattern prerequisites ignored (lz4)
- [x] **FIXED (2026-09-28):** lz4 puts objects in `cachedObjs/<md5 of the
  flags>/` via `$(C)/%/x.o: x.c | $(C)/%/.`:
  - The order-only list of a pattern rule was looked up under the target's
    key, so `cachedObjs/<hash>/.` was never made ("cannot touch"), and a
    pattern rule with no normal prerequisites never matched under -j.
  - Prerequisite lists were expanded when building, under target-specific
    values; make expands them when reading the rule, so the hash (and the
    directory) differed from make's. They are now expanded at parse time.
  - Target-specific `+=` stacked (`-DNDEBUG` six times): parse_makefile did
    not reset target-specific variables, order-only lists and vpath before
    re-parsing, and a target's values could be applied twice.
  - `vpath` in an included makefile was ignored; `vpath pattern` (clear) and
    bare `vpath` are supported.
  - Default `ARFLAGS = rv` (also LD, OBJC, MAKEINFO) was missing; lz4 hashes
    it into the library's directory, so make rebuilt liblz4.a after smak.
  Tests: `test/test_prereq_semantics.sh`.

### Recipes not echoed under -j; `.SILENT:` ignored
- [x] **FIXED (2026-09-28):** the job-master printed a job's command only when
  it went to a worker, and then as one block that was silent if any line had
  `@`. Lines run as job-master builtins, relay sub-make jobs and recursive
  make lines were never echoed. Each job now records the lines make would
  print (expanded, without `@` lines) and prints them once, through the
  same channel as worker output so they stay ordered. `.SILENT:` (lz4:
  `$(V)$(VERBOSE).SILENT:`) is honored, with or without prerequisites.
  A precomputed worker command list also kept parts the job-master had
  already run as builtins, so `@echo cc; touch $@` printed twice.
  Tests: `test/test_prereq_semantics.sh`.

### A failed `$(MAKE) -C sub` did not stop the recipe
- [x] **FIXED (2026-09-28):** sequential smak ignored the sub-make's exit
  status (lz4 printed "lz4 build completed" and exited 0 after programs
  failed). Under -j, every line after a recursive make was forked in
  parallel with it, so `ln -sf programs/lz4 .` ran before lz4 existed; the
  lines now run in order in one child and stop at a failure (`;` continues,
  as in the shell). Relay jobs run as job-master builtins now report their
  failure (`smak: *** [all] Error 1`).
  Tests: `test/test_prereq_semantics.sh`.

### zstd: conditionals, commas, command-line variables, vpath spelling
- [x] **FIXED (2026-09-28):** found by smak-buildtest on zstd:
  - Every function split its arguments at every comma:
    `$(shell cc -Wa,--noexecstack ... 2>$(VOID))` ran `cc -Wa` without the
    redirect ("unrecognized option -Wa" on every run). Functions now split
    only as many arguments as they take.
  - `ifeq`/`else ifeq` arguments were expanded inside inactive branches,
    running `$(shell md5 ...)` meant for Darwin.
  - `ifdef`/`ifndef`/`?=` ignored command-line variables: zstd's
    `$(MAKE) $@ BUILD_DIR=obj/..` under `ifndef BUILD_DIR` recursed without
    end. A same-directory `$(MAKE) target VAR=..` was also built in-process
    with the variables dropped; it now runs a real sub-make.
  - vpath results were made relative by stripping "$dir/", which turned
    `/src/lib//common/x.c` into `/common/x.c`; make uses the entry as
    spelled.
  - `-o $@` from `$(OUTPUT_OPTION)` stayed unexpanded (automatic variables
    brought in by the last expansion step were not substituted).
  - Pattern-specific variables (`%-release : DEBUGFLAGS :=`) were ignored,
    so the flags hash (object directory) differed from make's.
  - A recipe line continued inside `$(if ..,\` expands to `    @echo ..`:
    the `@` after whitespace was passed to the shell. Under -j, a target
    whose recipe mixed builtin and other lines ran the builtin lines in the
    client and again in the job-master; the client now sends such a target
    once.
  Tests: `test/test_make_functions.sh`, `test/test_prereq_semantics.sh`.

### zstd -j: relayed sub-makes deadlocked; more missing defaults
- [x] **FIXED (2026-09-29):** zstd builds through three levels of sub-make
  (`-C lib lib-release` → `$(MAKE) libzstd.a BUILD_DIR=obj/conf_<hash>`),
  and `smak -j4` hung in several ways, one after the other:
  - The inner sub-make submits `libzstd.a`, the very target whose job is
    running it: the job-master saw it as running and never dispatched it.
    The inner job is now queued under a path-equivalent name (`dir/./x`).
  - Recipe-less targets (`lib: libzstd.a libzstd`) are never submitted by
    a relay, so jobs depending on them waited forever; the relay now
    depends on their prerequisites instead. Likewise `$(DEPFILES):` (no
    recipe, no prerequisites) is not submitted as a dependency.
  - A job depending on a composite target sat in its prerequisites' layer
    (never drained); sub-makes run by workers (not only job-master forks)
    now lift the layer gate, as the relays' jobs come in at other depths.
  - A relay job with no prerequisites was given this makefile's pattern
    prerequisites (`%.o: %.c` → a missing `obj/x.c`).
  - Builtins the job-master runs inline ran in its own directory, not the
    job's (`mkdir -p obj` made obj/ at the top).
  - `get_first_target` walked a hash: a `-C sub` sub-make without a goal
    built a random target (`out/x.d`) instead of the default goal.
  Also: `$(COMPILE.S)` and the other built-in `COMPILE.*`/`LINK.*`/
  `PREPROCESS.S` variables were missing (zstd's `.S` objects ran ` -o x.o`
  and a `-` prefix hid the failure); word functions counted a leading blank
  as an empty word (`$(addprefix $(DIR)/, $(OBJS))` linked `obj/`);
  `mkdir` without `-p` on an existing directory now fails as the real one
  does; the parse cache is written atomically.
  Tests: `test/test_prereq_semantics.sh`, `test/test_make_functions.sh`.

### -j incremental: relayed sub-make rebuilt an object but relinked nothing (jq)
- [x] **FIXED (2026-09-29):** smak-buildtest's incremental check on jq:
  touching src/builtin.c rebuilt src/.libs/builtin.o but not libjq.la or
  jq (and in another run linked jq while libtool was replacing
  .libs/libjq.so: "cannot find ./.libs/libjq.so"). The job-master
  dispatched a relay's jobs while the relay was still sending them, and
  decided which were up to date on each partial batch: libjq.la was judged
  against builtin.lo's old file because builtin.lo's job had already left
  the queue. A relay's jobs are now held until it has sent them all
  (CHILD_DONE), prerequisites being built by other jobs count as changed,
  and accepted relay jobs are marked queued so dependents wait for them.
  Tests: `test/test_prereq_semantics.sh` (relayed incremental relink).

### No-op runs remade targets make leaves alone (lua `all`, lz4 liblz4.so)
- [x] **FIXED (2026-09-29):** smak-buildtest's no-op check:
  - smak treats conventional names (all, clean, test, ...) as phony without
    a .PHONY declaration. lua's `all: $(ALL_T) ; touch all` creates a file
    `all`, which make then keeps as up to date; the extension now only
    applies when no regular file of that name exists (a test/ directory
    still does not hide `test`).
  - Sequential smak decided "needs rebuild" before building the
    prerequisites, propagating it upward. lz4's `liblz4.so.1:
    liblz4.so.1.10.0` (a phony re-linking a symlink) is remade every run
    but the file it points to keeps its time, so make does not remake
    liblz4.so. After building the prerequisites the target is now checked
    again by their (sub-second) times, as make does.
  Tests: `test/test_prereq_semantics.sh` (second run).

### redis: static pattern rules, `$(shell)` side effects, shell handling
- [x] **FIXED (2026-09-29):** found building redis (sequential now builds,
  -j in progress):
  - Static pattern rules (`$(OBJS): src/%.o: src/%.c`, and
    `$(OBJS): %.o:` carrying the recipe, jemalloc) were read as plain
    rules with literal `%` prerequisites. They now become one explicit rule
    per target, with `$*` set to the stem.
  - `$(@D)`/`$(@F)` (and `$(<D)` ...), `$(@:%.o=%.d)`, `$+` (with
    duplicates; `$^` now drops them) were unsupported.
  - A substitution reference did not expand references inside its pattern:
    `$(C_SRCS:$(srcroot)%.c=$(objroot)%.sym)` returned the .c names, and
    the `%.sym` recipe then wrote over jemalloc's source files.
  - `release_hdr := $(shell ./mkreleasehdr.sh)` creates release.h while
    parsing; a parse loaded from the cache skipped it. Parse-time
    `$(shell)` commands are now recorded and re-run when the cache is
    loaded (a different output means a stale cache). `$(shell)` output
    newlines become spaces.
  - `<tab>vpath %.c ../modules/vector-sets` inside a conditional was ignored.
  - `# ...` inside `$(...)` is literal, not a comment.
  - Commands were run with Perl's one-string exec, which for "cmd 2>&1"
    handles the redirect itself and execs the words directly unless it sees
    a metacharacter it knows: `$(AR) $@ $(OBJS)	# DLL needs ...` passed
    "#", "DLL", ... to ar, and `PROG_SUFFIX='' scripts/build.sh` exec'd
    "PROG_SUFFIX=". /bin/sh is now called explicitly; the worker's direct
    exec keeps empty quoted arguments. A trailing comment no longer hides a
    failing command's status (the marker was commented out).
  - Echoed commands showed smak's internal `$$` placeholder (` DOLLAR `):
    tmux's automake compile lines all "differed from make".
  - `cd dir && $(MAKE)` lines were echoed twice.
  - The worker's `rm -rf` builtin lost the `r` (`$1` reset by a match).
  - -j: a relay capturing its targets also expanded recursive makes, so
    `module_tests: redis-server ; $(MAKE) -C ../tests/modules` built the
    modules at once (and again later), racing `make clean` there.
  - -j: `$(MAKE) -C src distclean` run in-process sent src's targets on the
    parent's job-server connection; that job-master looked them up in its
    own makefile and ran nothing. The in-process child now relays like a
    sub-smak (`Smak::relay_to_job_server`, shared with smak.pl).
  Tests: `test/test_make_functions.sh`, `test/test_prereq_semantics.sh`,
  `test/test_gnu_make_compat.sh`.

### redis -j: sub-makes starved the workers; a relay never completed
- [x] **FIXED (2026-09-29):** redis -j4 (top → scripts/build.sh → src →
  deps → hiredis, jemalloc, ...) hung twice:
  - All four workers ran sub-makes waiting for their own jobs, which then
    had no worker. As GNU make gives each sub-make an implicit job slot,
    the job-master now adds a worker per connected sub-make relay (up to a
    cap), keeping -jN workers for real jobs. Late extra workers exit
    quietly if the build has finished.
  - `make distclean` runs in deps/ twice (from src's distclean and from
    deps' own .make-cflags rule). The second relay's `distclean` was taken
    as already done: its job was dropped without telling the relay, which
    waited forever. Each relay's targets are now decided afresh (phony
    targets run again, as in a separate make), and a dropped job notifies
    its relay.
  - `kill -USR1 <smak-server>` writes the scheduler state (queued jobs with
    their dependencies' status, running jobs, relays and their outstanding
    targets) to /tmp/smak-jobmaster-<pid>.state.
  Also: a missing included makefile that has a rule (`-include
  Makefile.dep`) is built and the makefiles are read again, as in make.

### CMake interpreter: ALIAS targets, PROJECT_SOURCE_DIR, `\;`, file(READ) ranges
- [x] **FIXED (2026-09-29):** smak-buildtest interp mode on zlib-cmake and
  libuv:
  - `add_library(ZLIB::ZLIB ALIAS zlib)` created a separate (empty)
    target, so linking the alias pulled no include directories
    ("zlib.h: No such file") and no library. Aliases now name the same
    target, in link lines and dependencies too.
  - project() did not set PROJECT_SOURCE_DIR/PROJECT_BINARY_DIR (libuv:
    `$<BUILD_INTERFACE:${PROJECT_SOURCE_DIR}/include>` → -I/include), nor
    the version variables or PROJECT_IS_TOP_LEVEL; it used the top source
    dir for a project() in a subdirectory.
  - `"\;"` in a quoted argument is kept as `\;`; lists split on unescaped
    `;` only and `\;` becomes `;` in the elements (zlib builds
    zconf.h.cmakein with `string(APPEND OUT "\;" ${item})`).
  - file(READ) ignored OFFSET/LIMIT/HEX (zlib reads zconf.h in two parts:
    the text came out twice).
  - check_include_file looked only in /usr/include: compiler headers such
    as stdarg.h were "not found" (HAVE_STDARG_H). It now asks the compiler.
  - target_link_options (zlib's infcover: -coverage).

### VPATH-resolved `$<` gets a `./` prefix, so binaries differ from make's
- [ ] **Symptom (smak-buildtest, iverilog):** smak compiles
  `-c ./../libmisc/LineInfo.cc` where make uses `-c ../libmisc/LineInfo.cc`.
  The build works, but `__FILE__` strings and debug info differ, so `ivl`,
  `ivlpp` and `driver/iverilog` are not byte-identical to make's.

### CMake metadata mode: link commands run from the wrong directory
- [x] **FIXED (2026-09-28):** SmakCMake runs each `link.txt` line as
  `cd <target binary dir> && ...` (replacing regex path rewriting that missed
  `../libz.a`), parses every Makefile2 target dependency including top-level
  `CMakeFiles/x.dir/all` and names with `-`/`.`, and appends the
  `cmake -E cmake_symlink_library` step from build.make as `ln -sf`. zlib
  (cmake), cJSON and libuv build with smak and -j4, and `make` finds nothing
  left. Test: `test/test_cmake_link_dirs.sh`.
- [ ] **(original) Symptom (smak-buildtest, zlib-cmake, cJSON; cmake 3.28 Makefile
  generator):** every smak mode fails to link test executables with
  `/usr/bin/ld: cannot find ../libz.a` or `cannot find ../libcjson.so.1.7.19`.
  cmake's `link.txt` is written to run in the target's binary dir, e.g.
  `_build/test`, but smak runs it from the top build dir, so the relative
  library path points outside the tree. The same runs also show the open
  "links before its static-library dependency is archived" ordering problem:
  `undefined reference to cJSON_Delete`.
- **Hypothesis:** SmakCMake should set the job's `exec_dir` to the target's
  `CMakeFiles/<t>.dir/..` directory, as cmake's `build.make` does with
  `cd <dir> && ...`.

### `smak <goal>` with no rule for the goal exits 0 silently
- [x] **FIXED (2026-09-05):** `Smak::goal_has_rule` (Smak.pm) + a pre-build check
  in smak.pl over the command-line goals: a goal with no explicit rule (incl.
  variable-expanded keys like `$(EXE)$(EXEEXT)`), no matching pattern/suffix/
  built-in implicit rule, no VPATH hit and no file behind it now stops with
  `smak: *** No rule to make target 'X'.  Stop.` (non-zero). Dependencies keep
  the existing leniency (assumed to exist). Test: `test/test_no_rule_goal.sh`.
- **Symptom:** `smak nosuchtarget` and `smak -n nosuchtarget` printed nothing
  and exited 0 (GNU make: error, exit 2). Surfaced as `smak install` in a
  cmake-metadata build dir "succeeding" in 5 s having installed nothing
  (Trilinos 14.4 for Xyce).
- **Cause:** the job-master's queue path treats a target with no rule, no
  deps and no file as "assume it exists" (Smak.pm, `No rule for target ...
  assuming it exists`), which is meant for source-file dependencies but was
  applied to top-level goals too.

### SmakCMake (cmake-metadata mode): no `install` / `clean` / `test` targets
- [x] **FIXED (2026-09-05):** `generate_smak_rules` now synthesizes CMake's
  special targets from the metadata when `cmake_install.cmake` exists:
  `install` (deps `all`), `install/fast`, `install/local`, `install/strip`,
  `preinstall`, `test` (ctest, if found next to cmake) and `clean` (rm of all
  known objects/outputs). Verified: `smak install` installed Trilinos 14.4
  (48 libs, 3257 headers, TrilinosConfig.cmake) in 65 s. Test:
  `test/test_cmake_special_targets.pl`.
- **Symptom:** SmakCMake only generated per-target compile/link rules and
  `all`; the top-level Makefile's `install: preinstall ; cmake -P
  cmake_install.cmake` was never read, and (bug above) the missing goal was
  silently accepted.

### CMake interp: linked executables/shared libs get no build-tree RPATH
- [x] **FIXED (2026-09-28):** executables and shared libraries that link
  in-project shared libraries get `-Wl,-rpath,<their build dirs>` unless
  CMAKE_SKIP_BUILD_RPATH / CMAKE_SKIP_RPATH is set. The interpreter also
  honors OUTPUT_NAME, VERSION and SOVERSION (real file, soname, symlinks)
  instead of always writing lib<target>.so. Test:
  `test/test_cmake_link_dirs.sh` (interp cases).
- [ ] **(original) Symptom (2026-09-05, Xyce 7.11 via `smak -cmake`, BUILD_SHARED_LIBS=ON):**
  `src/Xyce` links fine but fails to start: `libXyceLib.so: cannot open shared
  object file`. The generated link.txt has no `-Wl,-rpath,<build dirs>`; real
  cmake adds the build-tree RPATH by default (CMAKE_SKIP_BUILD_RPATH=OFF) and
  only strips it at install time. Workaround: LD_LIBRARY_PATH wrapper
  (`~/tools/xyce/bin/Xyce`).
- **Hypothesis:** the link-command generator in SmakCMakeInterp should append
  `-Wl,-rpath,<dir>` for every in-project shared library the target links
  (plus CMAKE_INSTALL_RPATH / `$ORIGIN` entries when set), unless
  CMAKE_SKIP_BUILD_RPATH is ON.

### CMake interpreter: install.sh/export name a shared library by target, not OUTPUT_NAME; re-run configure rewrites unchanged configure_file outputs — FIXED 2026-10-10
- [x] **Symptom (xyce-build, 2026-10-10, after the fresh configure above):** the
  link step honours `set_target_properties(XyceLib PROPERTIES OUTPUT_NAME xyce)`
  and produces `src/libxyce.so`, but the generated `install.sh` copied
  `src/libXyceLib.so` (target name) — `_cp_file` silently counts a missing
  source as skipped, so `sh install.sh` as root installed `bin/Xyce` and the
  headers but no library; the installed binary only ran via its build-tree
  RPATH. The exported `_export_XyceLibTarget_XyceTargets.cmake` likewise
  pointed consumers at `lib/libXyceLib.so`.
- [x] **Symptom 2:** a re-run of the configure (now automatic when an input
  changes) rewrote every `configure_file` output even when the content was
  identical, so `Xyce_config.h` got a new mtime and the whole library would
  recompile. cmake leaves an unchanged output alone.
- **Fixed:** the install.sh generator and the export writer use
  `_target_output_files` (OUTPUT_NAME, VERSION, SOVERSION) — install.sh copies
  the real file and recreates the `libfoo.so.1 -> libfoo.so.1.2.3`,
  `libfoo.so -> libfoo.so.1` links (`_ln_file`); `configure_file` compares the
  new text with the existing output and returns without writing when equal.
  Tests: test_cmake_interp_modules (OUTPUT_NAME/VERSION in install.sh and the
  export file, DESTDIR install of the links, mtime kept across a re-run).
- **Still seen (not fixed):** right after the re-run configure, the first
  `smak -n` (dry run) in xyce-build regenerated the custom-rule outputs
  (bison/flex `ExpressionParser.cxx`, `N_DEV_ReactionParser.cxx`,
  `location.hh`, and `timestamp.h`) although their inputs were unchanged, so
  7 objects recompile once; a dry run should execute nothing.
- **Still seen 2 (not fixed):** the installed executable keeps its build-tree
  RUNPATH. `readelf -d /usr/local/bin/Xyce` shows
  `RUNPATH [/usr/local/src/xyce-build/src]`, so the installed binary loads
  the build-tree `libxyce.so` ahead of the installed `/usr/local/lib/libxyce.so`
  (identical today, silently diverges after the next build-tree rebuild).
  Real cmake relinks at install with `CMAKE_INSTALL_RPATH` (empty by default,
  i.e. no RUNPATH) unless `CMAKE_BUILD_WITH_INSTALL_RPATH` is set. install.sh
  just copies the file. Fix options: emit `patchelf --remove-rpath` /
  `chrpath -d` in install.sh when available, or link the executable a second
  time without `_build_rpath_flag` into an install staging dir. Harmless for
  the regress harness (tests build-area binaries).

### CMake interp: install/packaging commands report errors that are not errors
- [ ] **Symptom (2026-09-05, Xyce 7.11 CMakeLists via `smak -cmake`):** the
  interpreter prints `CMake Error: Bad COMPATIBILITY value used for
  WRITE_BASIC_CONFIG_VERSION_FILE(): "AnyNewerVersion"`, `No VERSION specified
  for WRITE_BASIC_CONFIG_VERSION_FILE()`, `INSTALL_PREFIX must be an absolute
  path` and `CPack welcome resource file ... could not be found`, yet exits 0
  and generates a complete build (147 targets). Real cmake accepts all of
  these. Cosmetic for building (install/export/CPack are documented no-ops)
  but alarming; `write_basic_package_version_file` should accept
  `AnyNewerVersion|SameMajorVersion|SameMinorVersion|ExactVersion` and take
  VERSION from `PROJECT_VERSION`, and CPack `include(CPack)` should be a quiet
  no-op.
- **Also:** `Argument "CMAKE_PROJECT_VERSION_MAJOR" isn't numeric in numeric
  ge (>=) at SmakCMakeInterp.pm line 756` x4 — same class as the open
  `EQUAL` entry below (unset/unexpanded operand in a numeric comparison);
  `GREATER_EQUAL` needs the same treatment.


### CMake interp: `if(X EQUAL Y)` warns on non-numeric operands; `-D` define not honored
- [ ] **Symptom (2026-06-17):** `smak -cmake ../yosys -DCMAKE_BUILD_TYPE=Release
  -DBUILD_SHARED_LIBS=ON -DYOSYS_WITHOUT_ABC=ON` on yosys 0.66 produced no
  CMakeCache/Makefile. Emits `Argument "git_result" isn't numeric in numeric eq
  (==) at SmakCMakeInterp.pm line 752`, and still tripped yosys's `abc is not
  configured as a git submodule` check *despite* `-DYOSYS_WITHOUT_ABC=ON`.
- **Where:** `SmakCMakeInterp.pm:752` — the `EQUAL` predicate evaluates a Perl
  numeric `==` on the dereferenced operands. yosys compares a git-describe result
  variable that is unset/"UNKNOWN" against a number; real CMake handles a
  non-numeric `EQUAL` operand gracefully (no error), Perl warns and coerces to 0,
  giving the wrong branch. Separately the `-DYOSYS_WITHOUT_ABC=ON` command-line
  define did not reach the `if(NOT YOSYS_WITHOUT_ABC)` branch (option default
  still in effect).
- **Workaround used:** smak's bundled real cmake
  (`/usr/local/share/smak/cmake-3.31.4-linux-x86_64/bin/cmake`) configured +
  built yosys cleanly (rc=0). This is the shim's intended `SMAK_CMAKE_REAL`
  fallback path.
- **Hypothesis:** (1) `EQUAL`/`LESS`/`GREATER` should detect non-numeric operands
  and follow CMake semantics (string/zero, no Perl numeric warning); (2) `-D<var>`
  command-line defines must be seeded into the variable/cache scope *before* the
  `if()` conditions referencing them are evaluated.

### nvc build: generated VHDL bootstrap libraries left incomplete
- [x] **VERIFIED FIXED (2026-06-06):** `cd /usr/local/src/nvc-build && rm -rf lib
  && smak -j16` now produces the COMPLETE lib (all `lib/std` packages incl.
  STANDARD-body/TEXTIO, `ieee.08` NUMERIC_STD, `sv2vhdl` SV_DISPLAY_PKG, all
  std/ieee/nvc .08/.19 variants) and `run_regr wait1` -> ok, with smak alone (no
  `make -k` fallback). The relay dispatch (Smak.pm ~13987-14074) now collects all
  chained recursive makes (`for $k ($i..$#cmd_parts)`) and forks each descent;
  the generated-tool chain (libs built by running the just-built `bin/nvc`) is
  driven to completion. Reproduced clean in 5 synthetic shapes too. Left checked
  here for history.
- [ ] **(original) Symptom:** `smak -j16` in an autotools `nvc` out-of-tree build links
  `bin/nvc` correctly, but the VHDL support libraries under `lib/` are
  truncated: `lib/std/` holds only `STD.STANDARD` (no `STD.STANDARD-body`,
  no `STD.TEXTIO`, no `STD.ENV`), and `lib/ieee`, `lib/ieee.08`, `lib/nvc`
  are left completely empty. `run_regr wait1` then dies with
  `** Fatal: (init): missing body for package STD.STANDARD`.
- **Surfaces in:** building `/usr/local/src/nvc` into `/usr/local/src/nvc-build`
  (sv2ghdl SV-Test regression bring-up, 2026-06-01).
- **Hypothesis:** These libraries are *generated by running the freshly-built
  `nvc` binary* to analyse `../nvc/lib/{std,ieee,...}/*.vhd` — a bootstrap
  (generated-tool) dependency. smak's recursive/relay layer doesn't drive
  that chain to completion: it appears to stop after the first package of the
  first library, so the tool-built artifacts that later targets depend on are
  missing/out-of-order. Related to how the relay captures targets whose recipe
  invokes a just-built binary rather than the compiler.
- **Workaround:** plain `make -j16` builds the std-93 + ieee-93 + nvc libs so
  `run_regr wait1` → `ok`, but a *single* make after smak still leaves the
  higher-std variants incomplete (`lib/ieee.08`/`lib/ieee.19` missing
  NUMERIC_STD, `lib/sv2vhdl` missing SV_DISPLAY_PKG) because smak's partial lib
  files look up-to-date by timestamp. To force a complete set: `rm -rf lib &&
  make -k -j16`. NOTE this also surfaced a genuine missing dep — `python3-dev`
  (`Python.h`) is required to build `lib/sv2vhdl/libresolver.so` (the federation
  resolver); without it a from-scratch `make` aborts (exit 2) before finishing
  the VHDL libs, hence the `-k`. With `python3-dev` installed a plain `make`
  completes everything.
- **Repro:** `cd /usr/local/src/nvc-build && rm -rf lib && smak -j16 && ls lib/ieee.08 | grep NUMERIC_STD`

### Recursive sub-make descent left incomplete (iverilog subdirs)
- [x] **VERIFIED FIXED (2026-06-06):** removed the subdir final artifacts
  (`vpi/*.vpi tgt-*/*.tgt`) in a fully-configured `/usr/local/src/iverilog` and
  re-ran `smak -j16`: all descents rebuilt (vpi x7 + tgt-vvp/vhdl/null/stub x1),
  exit 0. The `$(foreach dir,$(SUBDIRS),$(MAKE) -C $(dir) all && ) true` chain
  (Makefile:134) is now fully dispatched. Same root fix as the nvc entry above.
- [ ] **(original) Symptom:** `smak -j16` in `/usr/local/src/iverilog` builds the top-level
  binaries (`ivl`, `ivlpp`, `vhdlpp`, `vvp`, `driver/iverilog`) and exits 0, but
  several recursive subdirectory builds never run: `vpi/*.vpi` (system.vpi,
  va_math.vpi, …) and the code-generator targets `tgt-vvp/vvp.tgt`,
  `tgt-vhdl/vhdl.tgt`, `tgt-null/null.tgt`, etc. are missing. `smak -n` afterwards
  still lists `smak -C vpi all && smak -C tgt-vvp all && …` as pending — i.e. the
  relayed child makes for those dirs were skipped, not executed. iverilog is
  unusable without tgt-vvp.
- **Surfaces in:** building `/usr/local/src/iverilog` (sv2ghdl SV-Test bring-up,
  2026-06-01). Same root area as the nvc bug above and "Built-ins not used in some
  parallel modes" — the recursive-make relay layer.
- **Hypothesis:** the top-level rule chains many `smak -C <dir> all` via `&&`;
  the relay captures/launches the first few (ivlpp/vhdlpp/vvp did build) but the
  later descents (vpi, tgt-*) are dropped, and the parent still reports success.
- **Workaround:** plain `make -j16` in the same tree builds vpi/*.vpi and all
  tgt-*/*.tgt; no errors.
- **Repro:** `cd /usr/local/src/iverilog && make distclean; ./configure && smak -j16 && ls vpi/*.vpi tgt-vvp/*.tgt`

### Relay double-prefixes paths at 2-level nesting (recursive-make dependency target)
- [x] **FIXED (2026-06-07):** the relay child (smak.pl, ~line 1128) submitted
  each captured target by its key (relative to the child's cwd) paired with the
  recipe's `exec_dir`, but the job-server qualifies a job as `exec_dir/target`.
  At depth >=2 the key carried a sub-make dir prefix that `exec_dir` already
  contained -> double. Fix: before SUBMIT_JOB, re-express target/deps/siblings
  *relative to exec_dir* via `File::Spec->abs2rel(rel2abs($key,$cwd),$exec_dir)`
  -- a no-op for the correct single-level case, collapses the redundant prefix
  at depth >=2. (make.pl is a symlink to smak.pl, so covered.) Verified:
  test_nested_make passes in parallel (re-enabled +x); the doubled path is gone;
  and NO regression -- smakcomb 9/9, 12-dir chain 12/12, nvc lib bootstrap
  (run_regr wait1 ok), iverilog vpi+tgt descents all rebuild via smak -j16.
- [ ] **(original) Symptom (found 2026-06-06):** under `-j`, a 2-level nested build where a
  recursive make is the recipe of a *dependency target* HANGS. Top `app:
  lib/lib.a` with `lib/lib.a:` -> `$(MAKE) -C lib all`, and lib's `lib.a:` ->
  `$(MAKE) -C src all`. The job-server relay accumulates the subdir prefix
  twice for the grandchild: it queues `lib/src/src/util.o` (doubled `src/src`)
  whose dep `lib/src/src/util.c` never exists, so it's deferred forever ->
  "Waiting for layer 1 to drain (... 1 deferred)" -> hang until parent dies.
- **Surfaces in:** test_nested_make in parallel modes (was hidden -- the test
  file lacked +x so the suite skipped it; chmod'ing it exposed this). 1-level
  nesting and chained `make -C a && make -C b` are fine (verified); nvc/iverilog
  build fine. Specific to recursive-make-as-dependency-target at depth >=2.
- **Root area:** the relay child's target-path prefix accumulation across nested
  child relays (NOT the in-process merge at ~Smak.pm:911-928, which is correct
  for one level). `target_with_prefix` is applied with an already-prefixed
  target. Cf. the original "double path prefix" gotcha.
- **Repro:** `mkdir -p t/lib/src; cd t; <build the 3 Makefiles above>; smak -j4 all`
  -> hangs; `smak all` (sequential) works.
- **Status:** FIXED (above) -- test_nested_make re-enabled (+x) and passing.
  test_dnsmasq stays non-executable pending the exit-77 harness fix below.

### test_dnsmasq exit 77 (skip) miscounted as failure
- [x] **FIXED (2026-09-28):** run-regression reports exit 77 from the first
  mode as SKIP and does not run or score the other modes; test_dnsmasq is
  executable again (it skips when /usr/local/src/dnsmasq is absent).
- [ ] **(original) Symptom:** with +x, test_dnsmasq exits 77 ("SKIP: dnsmasq dir not found")
  but run-regression scores any non-0/non-124 mode exit as FAIL, so it shows as
  failed. **Fix:** honor exit 77 as skip in the per-mode scoring (all 6 mode
  checks in run-regression). Left non-executable for now.

### Job-server startup race
- [x] **FIXED (2026-09-28):** the job-master created its port file and then
  wrote the ports, and the client started reading as soon as the file
  existed, so it could see an empty or partial file ("Cannot connect to
  job-master: Connection refused"). Stale port files from earlier servers
  with a reused PID were also accepted. The file is now written to `.tmp` and
  renamed, carries a per-start token the client checks, the client retries
  the connect briefly, and it kills the job-master it forked if it gives up
  (an orphaned server held the caller's stdout open, hanging `$(...)`).
  Stress test: 0 failures in 40 starts (was ~1 in 10).
- [ ] **(original) Symptom:** `smak: Job-master connection lost during worker startup`
- **Surfaces in:** test_dryrun, test_command_prefixes, test_objext_expansion,
  test_echo, test_modify, test_timeout. Mostly the Sequential/Cache mode of
  the regression matrix. Failure rate is non-deterministic; the same test
  passes in other modes of the same run.
- **Hypothesis:** Worker fork/exec races the master accept(); the master
  closes the listen socket before the worker connects, or the connect()
  syscall hits the closed socket. Could be sigchld handling.
- **Repro:** `cd test && ./run-regression -j 8 --filter dryrun`
- **Hardened (2026-06-06):** the *consequence* of all workers failing (the
  silent infinite hang) is fixed — the job-master now fails loudly with
  "no workers available" instead of spinning forever (see the
  test_ssh_localhost entry). The underlying non-deterministic race itself was
  not reproduced in the current suite (33->34/39 pass; the rest were the
  IO::Pty harness dep). Leaving open pending a confirmed repro.

### Parallel runs in one directory shut down each other's job servers
- [x] **FIXED (2026-09-29):** `set kill_old_js = 1` (test/.smak.rc) sends
  SHUTDOWN to the server `.smak.connect` points to, which in a directory
  used by several smaks at once (run-regression -j runs its interactive
  tests in test/) is another run's live server: "Job-master connection lost
  during worker startup", SIGPIPE (rc 141) and other "flaky" failures. The
  port file now records the owning smak (`owner <pid>`); a server whose
  owner still runs is left alone. The job-master also waits for live but
  slow workers (loaded machine) instead of dying after 10 s, and the
  client waits for a live job-master's port file.
  After this the full suite passed (47/47, 2 skipped) for the first time,
  including test_autorescan and test_scanner below; they may have been
  victims of this too, but are left open until seen stable.

### autorescan misses post-deletion rebuild
- [ ] **Symptom:** `FAIL: test_auto.o was not rebuilt after deletion`
- **Surfaces in:** test_autorescan
- **Hypothesis:** The autorescan loop computes need-rebuild from cached
  mtimes; when an output file is deleted, the next pass needs to detect the
  missing file as "stale" rather than only comparing timestamps.

### Built-ins not used in some parallel modes
- [ ] **Symptom:** `FAIL: Built-ins not used in parallel mode`
- **Surfaces in:** test_recursive_parallel
- **Hypothesis:** The dispatch path that recognizes builtin-fork-able
  commands (echo, cd, …) is bypassed in certain parallel/cache combinations.
  Probably related to the recursive-make relay layer's interaction with
  `is_builtin_command()` in the dispatch loop.

### Scanner misses events under load
- [ ] **Symptom:** `FAIL: Not all events detected` (CREATE / MODIFY / DELETE)
- **Surfaces in:** test_scanner
- **Hypothesis:** inotify event coalescing or read-buffer drain timing.
  Test creates+modifies+deletes in quick succession; scanner reports a
  subset of the events.

### test_ssh_localhost: SSH-worker mode broken on localhost
- [x] **FIXED (2026-06-06):** when passwordless SSH to localhost IS available,
  the test ran the real `smak --ssh=localhost` and it HUNG 30s (not the
  environmental skip). Two real smak bugs in `spawn_ssh_worker` / job-master
  startup:
  1. **Wrong remote worker path** — SSH spawn launched `~/.cache/smak/smak-worker`
     (never staged → exit 127). Localhost shares our filesystem, so it now runs
     the local `$bin_dir/smak-worker -cd <cwd>` directly (no ~/.cache, no sshfs).
  2. **Silent infinite hang on 0 workers** — when ALL workers fail to start,
     `num_workers` decremented to 0, the startup loop exited, and the job-master
     advanced to its listen loop and spun forever (`workers=0 queued=1`) on jobs
     it could never run. Now: if `@workers==0 && @worker_assignments>0` it sends
     `JOBSERVER_NO_WORKERS` and exits; the parent reports
     "no workers available -- all N worker(s) failed to start" instead of
     hanging. (General robustness — applies to any worker-start failure, not
     just SSH.) Verified: `smak --ssh=localhost -j2` builds (2/2 workers),
     test_ssh_localhost.sh -> SUCCESS.

### Executable links before its static-library dependency is archived
- [x] **FIXED (2026-09-28):** the exe->library edge was lost because
  SmakCMake's Makefile2 parser only matched targets with a directory prefix,
  so top-level library targets were never recorded as dependencies. Covered
  by `test/test_cmake_link_dirs.sh` (static and shared library, seq and -j4,
  metadata and interp modes).
- [ ] **(original) Symptom (found 2026-07-10, while testing the ar `rm -f` fix):** a clean
  build of a project with a static library + an executable that links it returns
  **exit 1**, even though both artifacts are built correctly. smak dispatches the
  exe's link rule *before* the static lib's archive rule has completed: the first
  link fails (`libX.a` doesn't exist yet), the archive then runs, the exe
  re-links and succeeds — but the failed first attempt's nonzero status leaks
  into the overall run exit code.
- **Surfaces in:** any CMake-interp project with `add_library(<n> STATIC …)` +
  `add_executable` + `target_link_libraries(app <n>)`. Deterministic at `-j1`
  (rc=1 every run); at `-j4` it can pass (rc=0) by timing luck when the archive
  finishes before the link is attempted. NOT caused by the `rm -f` archive fix —
  reproduced identically with old code (`git stash`) at `-j1`.
- **Hypothesis:** the exe→`lib.a` edge is added as an *order-only* dep
  (`SmakCMake::generate_smak_rules`, ~L386-397 "Add as order-only dep"), which
  doesn't force the archive recipe to fully complete before the exe link is
  dispatched on the first build. Real make orders the exe link strictly after
  `lib.a`'s recipe (a normal prerequisite, not order-only).
- **Workaround:** re-run smak (2nd invocation: `lib.a` exists → exe links clean,
  rc=0), or ignore rc=1 when the expected artifacts exist.
- **Repro:** `add_library(mylib STATIC a.cpp b.cpp); add_executable(app main.cpp);
  target_link_libraries(app mylib)` → interpret+generate → `smak -j1` → rc=1,
  `app` present.

### No-op rebuild does not complete on large trees (rule re-derivation each run)
- [ ] **Symptom (found 2026-07-10):** running smak on an already-built large
  CMake tree with nothing changed does not finish within 120–300s and recompiles
  nothing (`rc=124` timeout, 0 compiles). Xyce = 98 targets / ~462 objects.
- **Surfaces in:** `/usr/local/src/xyce-build` over the 9p `/mnt/c` Windows mount
  (WSL). Pre-existing — reproduced with AND without the `.d` header-dep feature
  (gap 4), so not caused by it.
- **Hypothesis:** every smak invocation re-derives all rules (`try_cmake_project`
  re-parses CMakeCache/Makefile2/DependInfo/flags.make/link.txt for all targets)
  and re-runs the full staleness pass with no caching between runs — O(targets ×
  deps) of `stat()`, pathological when `stat` is slow (9p mount). The `.d`
  header-dep feature adds ~49s of depfile reads on 9p (file-read bound;
  negligible on native ext4, and scoped to in-tree headers).
- **Workaround:** build on native ext4 (e.g. `/home/claude`), NOT the 9p
  `/mnt/c` mount — already the documented guidance. A persistent
  rules/staleness cache across invocations would be the real fix.
- **Repro:** `cd /usr/local/src/xyce-build` (fully built) `&& time smak -j8` →
  does not complete.

### Intermediate files of implicit-rule chains were kept — FIXED 2026-09-30

- **Symptom:** redis `tests/modules`: `%.so: %.xo` and `%.xo: %.c` build
  `basics.so` through `basics.xo`, never named in the makefile. GNU make
  deletes such intermediates at the end (`rm ... basics.xo`); smak kept
  them (smak-buildtest: 48 files written that make does not write).
- **Fix:** `is_intermediate_candidate` (not mentioned as a target or
  prerequisite, made by an implicit rule, not .SECONDARY/.PRECIOUS/
  .NOTINTERMEDIATE/.PHONY); `needs_rebuild` accepts a missing intermediate
  whose sources are older than the target; made ones are deleted by the
  sequential build (and forked sub-makes) at their end, and under -j by the
  job-master before it reports IDLE (relayed sub-makes flag their jobs
  `INTERMEDIATE`, and the relay's up-to-date pass makes a missing one only
  when something needing it is remade). Tests: test_prereq_semantics
  "intermediate files (direct|sub)", ".PRECIOUS keeps an intermediate".

## Container deps (cross-distro)
Tests need these Perl/system packages installed:
- `perl-IO-Tty` (Tumbleweed) / `libio-pty-perl` (Debian/Ubuntu): for the
  PTY harness used by test_print, test_readline, test_nested, etc.
- `diffutils` (Tumbleweed): test_makecmp uses `diff` and `cmp`.
- `which` (Tumbleweed): nvc's autoconf macro uses `which llvm-config`.

## Recently fixed (kept for context)
- 2026-09-29 — smak-buildtest round (each has a regression test):
  zstd `-j` incremental (relayed .PHONY sub-make targets always run);
  server-mode `all` reported done while a relink was still queued
  (existing file counted as done); parse cache ignored included makefiles
  (automake .deps/*.Po header deps were lost); sub-second timestamps
  (redis fmtargs.h); suffix rule whose source another suffix rule makes
  (tmux cmd-parse.o got the built-in %.o: %.c); recipe backslash-newline
  kept for the shell and echo; `smak -n` printed `a && b && c`;
  SmakCMake `default_target`; CMake interpreter: modules from the cmake
  on PATH, check_type_size, file(STRINGS), *_OUTPUT_NAME, .manifest
  sources; extra worker's "Connection closed before environment
  received" at shutdown.
- 2026-04-25 — Perl precedence warning at `Smak.pm:4487`
  (`! $x =~ /\.dat$/` → `$x !~ /\.dat$/`). Was contaminating test diff
  output and causing test_command_prefixes / test_suffix_rules /
  test_autorescan to spuriously fail.
- 2026-04-25 — "New master connecting / connected / ready" STDERR messages
  gated on `$ENV{SMAK_DEBUG}` (were breaking dry-run diffs in tests using
  `2>&1`).
- 2026-04-25 — Worker-drain `while (my $line = <$socket>)` loop wrapped in
  `no warnings 'closed'` so a mid-drain disconnect doesn't emit
  `readline() on closed filehandle` to STDERR.

## 2026-07-01 — Deadlock: 515 jobs queued, all workers ready, nothing running (accel .so build)

`regress run nvc/regr-accel` (dispatch via smak `-j12 -f run.mk`) deadlocks in
the intermittent check with `current_dispatch_layer=0, max_dispatch_layer=0`,
515 jobs queued at layer 0, 12 workers ready, but nothing dispatched. First
queued job is an nvc accel `.so` build whose recipe is a two-step shell:

    cd /home/claude && gen_statemachine <in.v> <top> <out.so> \
      && gcc -O2 -shared -fPIC -o <out.so> <out.so>_nvc.c

i.e. a large fan-out of independent same-layer leaf jobs (one per accel module),
each a `A && B` compound. smak enqueues all 515 but never dispatches — layer-0
jobs sit "ready" with idle workers. Reproduces every run; `regress` auto-detects
(`smak dispatcher exited rc=32512`) and falls back to `make -j12`, which
completes fine — so it's a smak dispatch-loop bug on a wide single-layer job set
with compound `&&` recipes, not a build-correctness issue. Same family as the
recursive/generated-build incompleteness already noted for nvc-accel/iverilog.

## Out-of-tree (VPATH) builds: core target-existence not VPATH-aware

Found building Verilator out-of-tree (configure run from a separate build dir,
`VPATH = $(srcdir)`).

1. **obj_dbg recursive-capture chdir** — FIXED (create -C subdir if missing during
   dry-run capture).
2. **missing-intermediate check ignored VPATH** — FIXED (resolve_vpath before
   deciding a dep is missing).
3. **core target build ignored VPATH** — FIXED 2026-09-29. Under -j the
   target-existence check and needs_rebuild tested `-e "$dir/$target"` only,
   so an up-to-date `configure` in `$(srcdir)` was remade (autoconf in the
   build dir, "no input file"). Both now look the target up through VPATH
   (test_gnu_make_compat "up-to-date target found through VPATH"). Related,
   same day: `VPATH = $(srcdir) ...` was stored with its variable references
   unexpanded (iverilog), and a VPATH search result lost its leading ./.
4. **man-page tasks fail (OPEN)** — `help2man`/`pod2man` for verilator.1 etc.
   fail (exit 127 / exit 2) under smak's recipe-exec env though they succeed
   under make. Non-fatal to verilator_bin but aborts the default `all` goal.

Verilator itself builds fine with plain `make` out-of-tree; these are smak VPATH
gaps.

## cmake-shim: ramulator FetchContent fails under smak cmake (2026-08-24)
Vortex third_party/ramulator (`cmake ..`, cmake 3.x FetchContent for
argparse + ext/ spdlog/yaml-cpp): under the /usr/local/bin/cmake smak
shim configure dies with "CMake Error: No content details recorded for
argparse / No details have been set for content: argparse".  With
SMAK_CMAKE_REAL=1 the identical invocation configures clean (4.6s) and
builds.  Suspect the shim drops/reorders FetchContent_Declare state
(project re-entry?).  Repro: /home/claude/vortex/third_party/ramulator,
rm -rf build && mkdir build && cd build && cmake ..

### Pattern rules with no prerequisites skipped in job-server mode
- 2026-08-29.  A Makefile rule `out.%:` (recipe, no prerequisite) builds
  fine under GNU make and under smak's sequential in-process path, but the
  job-server path skips it: "Skipping pattern rule 'out.%' for target
  'out.1' (stem='1', no source file exists)" -> "No rule for target,
  assuming it exists" -> 0 jobs queued, exit 0 with nothing built.
  GNU make semantics: a pattern rule with an empty prerequisite list is
  applicable regardless of any source file existing.  The sequential path
  agreeing with make while the job-server path silently no-ops is the
  dangerous part (exit 0, no artifacts).  Repro: fsmspec/spansmoke history;
  workaround: explicit per-target rules.

### Recipe $$(...) substitution empty + failure exit not propagated
- 2026-08-29, fused-VeeR pipeline Makefile.  A recipe line of the form
  `out=$$(cmd | grep ...); echo "$$b: $$out"; ... || exit 1` (backslash-
  continued for-loop) ran under the job-server with the command
  substitution EMPTY (binary runs fine by hand) — some $$ / $( )
  expansion path mangles it.  Worse: the recipe's `exit 1` fired
  ("CERT FAIL" printed) but smak exited 0 overall — build failures in
  phony-target recipes are not propagated.  Workaround: put shell logic
  in a script, call it as a plain recipe line.

### nvc-build: modified src/vhdl2vlog.c not rebuilt (stale .o, exit 0)
- 2026-08-29.  `smak` in /usr/local/src/nvc-build exited 0 and relinked
  bin/nvc but did NOT recompile src/vhdl2vlog.o from the modified
  ../nvc/src/vhdl2vlog.c (object 6 days older than source) — the known
  incomplete-build class on this autotools tree.  `make` rebuilt it
  correctly.  Repro: touch nvc/src/vhdl2vlog.c; smak; check .o mtime.
