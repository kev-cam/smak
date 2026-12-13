package SmakCMake;
# SmakCMake - Parse CMake build directories directly into smak rule tables.
#
# Instead of interpreting CMake-generated Makefiles (which use cmake -E
# commands for dependency scanning, progress tracking, etc.), we read
# CMake's own metadata files:
#
#   CMakeFiles/Makefile2           - inter-target dependency graph
#   <target>.dir/DependInfo.cmake  - source → object mapping
#   <target>.dir/flags.make        - compiler flags
#   <target>.dir/link.txt          - link command
#   <target>.dir/compiler_depend.make - header dependencies
#
# This produces the same %fixed_deps / %fixed_rule tables that
# parse_makefile() builds from a regular Makefile.

use strict;
use warnings;
no warnings "once";   # %Smak::pseudo_deps, %Smak::fixed_order_only (Smak.pm has them)
use File::Find;
use File::Basename;
use Cwd 'abs_path';

# Detect whether a directory is a CMake build directory.
sub is_cmake_build_dir {
    my ($dir) = @_;
    return -f "$dir/CMakeCache.txt" && -d "$dir/CMakeFiles";
}

# Parse a CMake build directory and return a build description.
# Returns a hashref:
#   {
#     source_dir => '/path/to/source',
#     build_dir  => '/path/to/build',
#     targets    => { target_name => { ... } },
#     target_deps => { target_name => [dep_names] },
#     all_targets => [target_names in dependency order for 'all'],
#   }
sub parse_cmake_build {
    my ($build_dir) = @_;
    $build_dir = abs_path($build_dir) // $build_dir;

    my %info = (
        build_dir  => $build_dir,
        source_dir => '',
        targets    => {},
        target_deps => {},
        all_targets => [],
    );

    # Read CMakeCache for source dir and compiler info
    parse_cmake_cache("$build_dir/CMakeCache.txt", \%info);

    # Parse Makefile2 for the target dependency graph
    parse_makefile2("$build_dir/CMakeFiles/Makefile2", \%info);

    # Find and parse all target directories
    find_target_dirs($build_dir, \%info);

    return \%info;
}

# Parse CMakeCache.txt for key variables.
sub parse_cmake_cache {
    my ($cache_file, $info) = @_;
    open(my $fh, '<', $cache_file) or return;

    my %cache;
    while (<$fh>) {
        chomp;
        next if /^\s*#/ || /^\s*$/;
        if (/^(\w+):(\w+)=(.*)$/) {
            $cache{$1} = $3;
        }
    }
    close($fh);

    $info->{source_dir} = $cache{CMAKE_HOME_DIRECTORY} // '';
    $info->{cmake_command} = $cache{CMAKE_COMMAND} // 'cmake';
    $info->{c_compiler} = $cache{CMAKE_C_COMPILER} // 'cc';
    $info->{cxx_compiler} = $cache{CMAKE_CXX_COMPILER} // 'c++';
    $info->{fortran_compiler} = $cache{CMAKE_Fortran_COMPILER} // 'gfortran';
    $info->{ar} = $cache{CMAKE_AR} // 'ar';
    $info->{ranlib} = $cache{CMAKE_RANLIB} // 'ranlib';
    $info->{cache} = \%cache;
}

# Parse CMakeFiles/Makefile2 for the target dependency graph.
# Lines like:
#   packages/kokkos/core/src/CMakeFiles/kokkoscore.dir/all: packages/teuchos/core/src/CMakeFiles/teuchoscore.dir/all
#   all: packages/kokkos/all
sub parse_makefile2 {
    my ($makefile2, $info) = @_;
    open(my $fh, '<', $makefile2) or do {
        warn "SmakCMake: Cannot open $makefile2: $!\n";
        return;
    };

    my %target_deps;  # raw: "kokkoscore.dir/all" => ["dep.dir/all", ...]
    my %all_deps;     # top-level "all" deps
    my %all_edges;    # all / <dir>/all -> what it makes: <dir>/all, <t>.dir/all

    while (<$fh>) {
        chomp;
        if (m{^((?:\S+/)?all):\s*(\S+)\s*$} && $1 !~ m{\.dir/all$}) {
            push @{$all_edges{$1}}, $2;
        }
        # [dir/]CMakeFiles/target.dir/all: [dir/]CMakeFiles/dep.dir/all ...
        # (top-level targets have no dir prefix; names may contain - and .)
        if (m{^(?:\S+/)?CMakeFiles/([^/\s]+)\.dir/all:\s*(.*?)\s*$}) {
            my ($target_name, $rest) = ($1, $2);
            $target_deps{$target_name} //= [];
            for my $dep_name ($rest =~ m{(?:^|\s)(?:\S+/)?CMakeFiles/([^/\s]+)\.dir/all\b}g) {
                push @{$target_deps{$target_name}}, $dep_name;
            }
        }
        # all: packages/foo/all  (top-level)
        elsif (/^all:\s+(\S+)\/all\s*$/) {
            my $pkg_path = $1;
            # Resolve to actual target names via sub-targets
            $all_deps{$pkg_path} = 1;
        }
    }
    close($fh);

    $info->{target_deps} = \%target_deps;
    $info->{all_deps_raw} = \%all_deps;
    # the targets in ALL (an EXCLUDE_FROM_ALL directory or target is not
    # reached from the top `all`)
    my (%in_all, %seen);
    my @q = ('all');
    while (defined(my $n = shift @q)) {
        next if $seen{$n}++;
        for my $m (@{$all_edges{$n} || []}) {
            if ($m =~ m{(?:^|/)CMakeFiles/([^/\s]+)\.dir/all$}) { $in_all{$1} = 1 }
            else { push @q, $m }
        }
    }
    $info->{in_all} = \%in_all;
}

# Find all CMakeFiles/<target>.dir/ directories and parse their metadata.
sub find_target_dirs {
    my ($build_dir, $info) = @_;

    my @target_dirs;
    File::Find::find({
        wanted => sub {
            if (/\/CMakeFiles\/([^\/]+)\.dir$/ && -d $_) {
                my $name = $1;
                my $dir = $_;
                # Skip CMake internal test/probe directories
                next if $dir =~ m{/CMakeFiles/(?:CMakeTmp|FortranCInterface|CheckTypeSize)/};
                # Must have DependInfo.cmake to be a real build target
                if (-f "$dir/DependInfo.cmake") {
                    push @target_dirs, { name => $name, dir => $dir };
                }
            }
        },
        no_chdir => 1,
    }, $build_dir);

    for my $td (@target_dirs) {
        my $target = parse_target_dir($td->{name}, $td->{dir}, $build_dir, $info);
        $info->{targets}{$td->{name}} = $target if $target;
    }
}

# Parse a single target directory's metadata files.
sub parse_target_dir {
    my ($name, $dir, $build_dir, $info) = @_;

    my %target = (
        name     => $name,
        dir      => $dir,
        sources  => [],   # [{src => path, obj => path, depfile => path}, ...]
        flags    => {},    # {CXX_FLAGS => "...", CXX_DEFINES => "...", ...}
        link_cmd => '',    # full link command
        objects  => [],    # object file paths
    );

    # Parse DependInfo.cmake for source → object mapping
    parse_depend_info("$dir/DependInfo.cmake", \%target, $build_dir);

    # Parse flags.make for compiler flags
    parse_flags("$dir/flags.make", \%target);

    # build.make: what a source's own properties add to its compile
    # (set_source_files_properties) and to its object's prerequisites
    parse_build_make("$dir/build.make", \%target, $build_dir);

    # Read link.txt for the link command
    if (-f "$dir/link.txt") {
        open(my $fh, '<', "$dir/link.txt") or return \%target;
        local $/;
        $target{link_cmd} = <$fh>;
        chomp $target{link_cmd};
        close($fh);
    }

    # Versioned shared libraries/executables: build.make follows the link
    # with `cmake -E cmake_symlink_library libz.so.1.2.3 libz.so.1 libz.so`
    # (soname and dev symlinks the linked programs and installs need).
    if ($target{link_cmd} && open(my $bm, '<', "$dir/build.make")) {
        while (my $line = <$bm>) {
            next unless $line =~ /-E\s+cmake_symlink_(?:library|executable)\s+(\S+)((?:\s+\S+)+)\s*$/;
            my ($real, @names) = ($1, split(' ', $2));
            for my $n (@names) {
                next if $n eq $real;
                $target{link_cmd} .= "\nln -sf " . basename($real) . " $n";
            }
            last;
        }
        close($bm);
    }

    return \%target;
}

# Parse a target's build.make for each object's own compile, as cmake
# writes it (smak's CMake interpreter writes the same):
#
#   sub/CMakeFiles/t.dir/a.c.o: /src/sub/a.c
#   sub/CMakeFiles/t.dir/a.c.o: /src/extra.h              (OBJECT_DEPENDS)
#   	cd /b/sub && /usr/bin/cc $(C_DEFINES) -DA -I/x $(C_INCLUDES) -x c++ $(C_FLAGS) -Wall -MD ... -c /src/sub/a.c
#
# {compile}{<source>} = {compiler, lang, defines, lang_flag, flags}: the
# text around $(LANG_DEFINES), $(LANG_INCLUDES), $(LANG_FLAGS) (a source's
# COMPILE_DEFINITIONS and INCLUDE_DIRECTORIES, LANGUAGE, COMPILE_FLAGS and
# COMPILE_OPTIONS); {obj_deps}{<object>} = [prerequisites beyond the source]
sub parse_build_make {
    my ($file, $target, $build_dir) = @_;
    open(my $fh, '<', $file) or return;
    my %src_of;   # object -> its source (to leave the source out of obj_deps)
    # add_custom_command / add_custom_target rules: every rule block that is
    # not a compile, preprocess, link or one of cmake's own (build, clean,
    # depend, codegen, compiler_depend.ts), with build.make's variables
    my %vars;
    my %phony;
    my @blocks;                         # [target, [deps], [recipe lines]]
    my $blk;
    while (my $line = <$fh>) {
        chomp $line;
        if ($line =~ /^(\w+) = (.*)$/) {
            $vars{$1} = $2;
        } elsif ($line =~ /^\.PHONY : (.*)$/) {
            $phony{$_} = 1 for split ' ', $1;
        } elsif ($line =~ /^([^\s:#=%.][^\s:=]*):\s*(\S*)\s*$/) {
            $blk = undef if $blk && ($blk->[0] ne $1 || @{$blk->[2]});
            push @blocks, ($blk = [$1, [], []]) unless $blk;
            push @{$blk->[1]}, $2 if $2 ne '';
        } elsif ($line =~ /^\t(.*)$/) {
            push @{$blk->[2]}, $1 if $blk;
        } else {
            $blk = undef;
        }
        if ($line =~ /^(\S+\.o(?:bj)?):\s+(\S+)\s*$/) {
            my ($obj, $dep) = ($1, $2);
            next if $dep =~ m{(?:^|/)(?:flags\.make|build\.make|depend\.make|compiler_depend\.(?:ts|make))$};
            push @{$target->{obj_deps}{$obj}}, $dep;
            next;
        }
        next unless $line =~ /^\t(.*)$/;
        my $r = $1;
        next unless $r =~ /\$\((\w+)_DEFINES\)/;
        my $lang = $1;
        next unless $r =~ /\s-c\s+(\S+)/;
        my $src = $1;
        my $o = $r =~ /\s-o\s+(\S+)/ ? $1 : '';
        $r =~ s/^\s*cd\s+\S+\s+&&\s+//;
        my ($compiler, $rest) = split /\s*\$\(\Q$lang\E_DEFINES\)\s*/, $r, 2;
        next unless defined $rest && $rest =~ /\$\(\Q$lang\E_INCLUDES\)/ && $rest =~ /\$\(\Q$lang\E_FLAGS\)/;
        my ($defines, $after_inc) = split /\s*\$\(\Q$lang\E_INCLUDES\)\s*/, $rest, 2;
        my ($lang_flag, $after_flags) = split /\s*\$\(\Q$lang\E_FLAGS\)\s*/, $after_inc, 2;
        $after_flags //= '';
        # the source's flags: up to the dependency, output or input options
        my $flags = $after_flags;
        $flags =~ s/(?:^|\s+)(?:-MD\b|-o\s|-c\s).*$//;
        $target->{compile}{$src} = {
            compiler  => $compiler,
            lang      => $lang,
            defines   => $defines,
            lang_flag => $lang_flag,
            flags     => $flags,
        };
    }
    close $fh;
    my $own = qr{(?:^|/)(?:flags\.make|build\.make|depend\.make|compiler_depend\.(?:ts|make)|link\.txt)$};
    for my $b (@blocks) {
        my ($t, $deps, $cmds) = @$b;
        my @deps = grep { !/$own/ } @$deps;
        if ($t =~ m{(?:^|/)CMakeFiles/[^/]+\.dir/depend$}) {
            # what cmake makes before the target's objects
            $target->{pre} = [@deps];
            next;
        }
        next if $t =~ m{(?:^|/)CMakeFiles/[^/]+\.dir/(?:build|clean|codegen|requires|compiler_depend\.ts)$}
             || $t =~ /\.o(?:bj)?$/ || grep({ $_ eq 'cmake_force' } @$deps)
             || grep { /\$\(\w+_DEFINES\)|cmake_link_script|cmake_depends/ } @$cmds;
        if ($phony{$t}) {
            # add_custom_target's name: what it makes
            $target->{utility_deps} = [@deps] if $t eq $target->{name};
            next;
        }
        my @recipe;
        for my $c (@$cmds) {
            if ($c =~ /^\@?\$\(CMAKE_COMMAND\) -E cmake_echo_color\b.*"([^"]*)"\s*$/) {
                (my $m = $1) =~ s/'/'\\''/g;
                push @recipe, "\@echo '$m'";
                next;
            }
            $c =~ s/\$\$/\x00DOLLAR\x00/g;   # a $ for the shell, as smak's parser keeps it
            $c =~ s/\$\((\w+)\)/exists $vars{$1} ? $vars{$1} : "\$($1)"/ge;
            push @recipe, $c;
        }
        push @{$target->{custom}}, { out => $t, deps => \@deps, recipe => join("\n", @recipe) };
    }
    # the sources themselves are not extra prerequisites
    my %srcs = map { $_ => 1 } keys %{$target->{compile} || {}};
    for my $obj (keys %{$target->{obj_deps} || {}}) {
        $target->{obj_deps}{$obj} = [grep { !$srcs{$_} } @{$target->{obj_deps}{$obj}}];
    }
}

# Parse DependInfo.cmake.
# Format:
#   set(CMAKE_DEPENDS_DEPENDENCY_FILES
#     "/path/to/source.cpp" "relative/obj.o" "gcc" "relative/obj.o.d"
#     ...
#   )
sub parse_depend_info {
    my ($file, $target, $build_dir) = @_;
    open(my $fh, '<', $file) or return;

    my $in_deps = 0;
    my $in_check = '';  # language for CMAKE_DEPENDS_CHECK_<lang>
    while (<$fh>) {
        chomp;
        if (/set\(CMAKE_DEPENDS_DEPENDENCY_FILES/) {
            $in_deps = 1;
            $in_check = '';
            next;
        }
        # Older format: set(CMAKE_DEPENDS_CHECK_Fortran "src" "obj" ...)
        if (/set\(CMAKE_DEPENDS_CHECK_(\w+)/) {
            $in_check = $1;
            $in_deps = 0;
            next;
        }
        if ($in_deps || $in_check) {
            if (/^\s*\)/) {
                $in_deps = 0;
                $in_check = '';
                next;
            }
            my @fields;
            while (/\"([^\"]*)\"/g) {
                push @fields, $1;
            }
            if ($in_deps && @fields >= 4) {
                # New format: src obj compiler depfile
                my ($src, $obj, $compiler, $depfile) = @fields;
                # cmake >= 3.27 lists the link's own depfile here too, with
                # no source ("" "app" "gcc" "CMakeFiles/app.dir/link.d"):
                # not an object (it made the output a prerequisite of
                # itself).  Nor is a custom command's DEPFILE ("" out
                # "custom" depfile): it made the output's rule a compile of
                # no source.  That depfile names what the command read.
                if ($src eq '') {
                    $target->{custom_depfile}{$obj} = $depfile if $compiler eq 'custom';
                    next;
                }
                push @{$target->{sources}}, {
                    src     => $src,
                    obj     => $obj,
                    compiler => $compiler,
                    depfile => $depfile,
                };
                push @{$target->{objects}}, $obj;
            } elsif ($in_check && @fields >= 2) {
                # Old format: src obj (language from variable name)
                my ($src, $obj) = @fields;
                push @{$target->{sources}}, {
                    src     => $src,
                    obj     => $obj,
                    compiler => lc($in_check),
                    depfile => "$obj.d",
                };
                push @{$target->{objects}}, $obj;
            }
        }
    }
    close($fh);
}

# Parse flags.make.
# Format:
#   CXX_DEFINES = -DFOO
#   CXX_INCLUDES = -I/path ...
#   CXX_FLAGS = -O3 -std=c++17
sub parse_flags {
    my ($file, $target) = @_;
    open(my $fh, '<', $file) or return;
    while (<$fh>) {
        chomp;
        if (/^(\w+)\s*=\s*(.*)$/) {
            $target->{flags}{$1} = $2;
        }
    }
    close($fh);
}

# Parse a gcc -MD/-MF depfile ("target: dep1 dep2 \<newline> dep3 ...") and
# return the list of prerequisites (everything after the first colon). Used to
# add header dependencies to an object's rule so a header change rebuilds it.
sub _parse_cc_depfile {
    my ($file) = @_;
    open(my $fh, '<', $file) or return ();
    local $/; my $c = <$fh>; close($fh);
    return () unless defined $c;
    $c =~ s/\\\n/ /g;        # splice line continuations
    $c =~ s/^[^:]*:\s*//;    # drop the "target:" prefix (first colon)
    return grep { length } split /\s+/, $c;
}

# Generate smak rules from parsed CMake data.
# Populates the caller's %fixed_deps, %fixed_rule, %MV tables.
#
# For each target:
#   - One rule per source file: obj.o depends on src.cpp
#     Command: compiler $(DEFINES) $(INCLUDES) $(FLAGS) -MD -MT obj.o -MF obj.o.d -o obj.o -c src.cpp
#   - One link rule: lib.a depends on all obj.o files
#     Command: contents of link.txt
#
# For target-level deps:
#   - lib.a depends on dep_lib.a (from Makefile2 graph)
sub generate_smak_rules {
    my ($cmake_info, $fixed_deps, $fixed_rule, $MV, $makefile_key) = @_;
    $makefile_key //= 'CMakeLists.txt';

    my $build_dir = $cmake_info->{build_dir};
    my $targets = $cmake_info->{targets};
    my $target_deps = $cmake_info->{target_deps};
    my $info_in_all = $cmake_info->{in_all} || {};

    # Map target name → output file (library or executable)
    my %target_output;
    my @custom_outputs;   # add_custom_command outputs (for clean)

    for my $name (sort keys %$targets) {
        my $t = $targets->{$name};
        my $flags = $t->{flags};

        # Determine the target's sub-directory (absolute for cd commands)
        my $target_dir = $t->{dir};
        $target_dir =~ s{/CMakeFiles/[^/]+\.dir$}{};
        my $rel_dir = $target_dir;
        $rel_dir =~ s{^\Q$build_dir\E/?}{};
        $rel_dir = '.' if $rel_dir eq '';
        # Use absolute path for cd in compile/link commands
        my $abs_dir = $rel_dir eq '.' ? $build_dir : "$build_dir/$rel_dir";

        # Objects from DependInfo are relative to build_dir (e.g.,
        # "packages/foo/CMakeFiles/bar.dir/baz.o"), NOT relative to rel_dir.
        # All rule keys must use build_dir-relative paths consistently.

        # Build compile commands for each source
        for my $src_info (@{$t->{sources}}) {
            my $src = $src_info->{src};
            my $obj = $src_info->{obj};      # already build_dir-relative
            my $depfile = $src_info->{depfile};

            # Determine compiler from source extension
            my $compiler;
            # Obj/depfile may be absolute (old CMAKE_DEPENDS_CHECK format)
            # or relative to build_dir (new CMAKE_DEPENDS_DEPENDENCY_FILES)
            my $abs_obj = $obj =~ m{^/} ? $obj : "$build_dir/$obj";
            my $abs_depfile = $depfile =~ m{^/} ? $depfile : "$build_dir/$depfile";

            # Pick compiler and flags: as build.make compiles the source
            # (with the source's own properties), else by its extension
            my (@parts, $lang);
            if (my $ci = ($t->{compile} || {})->{$src}) {
                $lang = $ci->{lang};
                @parts = ($ci->{compiler},
                          $flags->{"${lang}_DEFINES"} // '', $ci->{defines},
                          $flags->{"${lang}_INCLUDES"} // '', $ci->{lang_flag},
                          $flags->{"${lang}_FLAGS"} // '', $ci->{flags});
            } elsif ($src =~ /\.f(?:90|95|03|08)?$/i || $src =~ /\.F(?:90|95|03|08)?$/i) {
                $lang = 'Fortran';
                @parts = ($cmake_info->{fortran_compiler});
                push @parts, $flags->{Fortran_DEFINES} // '';
                push @parts, $flags->{Fortran_INCLUDES} // '';
                push @parts, $flags->{Fortran_FLAGS} // '';
            } elsif ($src =~ /\.c$/) {
                $lang = 'C';
                @parts = ($cmake_info->{c_compiler});
                push @parts, $flags->{C_DEFINES} // '';
                push @parts, $flags->{C_INCLUDES} // '';
                push @parts, $flags->{C_FLAGS} // '';
            } else {
                $lang = 'CXX';
                @parts = ($cmake_info->{cxx_compiler});
                push @parts, $flags->{CXX_DEFINES} // '';
                push @parts, $flags->{CXX_INCLUDES} // '';
                push @parts, $flags->{CXX_FLAGS} // '';
            }
            # Fortran doesn't use -MD dependency tracking
            if ($lang eq 'Fortran') {
                push @parts, "-o $abs_obj -c $src";
            } else {
                push @parts, "-MD -MT $abs_obj -MF $abs_depfile -o $abs_obj -c $src";
            }
            {
                my $compile_cmd = "mkdir -p " . dirname($abs_obj) . " && " .
                    join(' ', grep { $_ ne '' } @parts);

                my $dep_key = "$makefile_key\t$obj";
                # Augment the object's prerequisites with the headers listed in
                # the compiler-generated .d depfile (from a prior build), the way
                # `make` -includes the .d. Without this a header-only change
                # (e.g. a regenerated configure_file output like Teuchos_config.h,
                # or a device .h struct edit) leaves the object stale -> silent
                # wrong results / ABI mismatch. Only existing files: a deleted
                # header can't leave a still-valid object, and a missing prereq
                # with no rule would otherwise wedge the build.
                my @deps = ($src);
                # OBJECT_DEPENDS (build.make's further prerequisites)
                push @deps, @{($t->{obj_deps} || {})->{$obj} || []};
                if (-f $abs_depfile) {
                    # Scope tracked headers to the project's own source and build
                    # trees — where iterative edits and configure_file
                    # regenerations happen (the cases that leave objects stale).
                    # Installed/system headers (Trilinos, libc) are the bulk of a
                    # .d — ~450 of ~460 per Xyce object — and never change in a
                    # dev cycle, so tracking them only bloats the dep graph (and
                    # its stat pass) 10x. If an installed header does change
                    # (a dependency reinstall), a clean rebuild is the norm.
                    my $sdir = $cmake_info->{source_dir} // '';
                    my %seen = ($src => 1);
                    for my $h (_parse_cc_depfile($abs_depfile)) {
                        next if $seen{$h}++;
                        next unless index($h, $build_dir) == 0
                                 || ($sdir ne '' && index($h, $sdir) == 0);
                        push @deps, $h if -f $h;
                    }
                }
                $fixed_deps->{$dep_key} = \@deps;
                $fixed_rule->{$dep_key} = $compile_cmd;
            }
        }

        # add_custom_command outputs, by build.make's rules (whose paths are
        # the top build directory's, where smak runs), with what a DEPFILE
        # names (build.make leaves that to compiler_depend.make, which only
        # cmake's depend step fills)
        for my $c (@{$t->{custom} || []}) {
            my $out = $c->{out};
            my %seen;
            my @deps = grep { !$seen{$_}++ } @{$c->{deps}};
            if (my $df = ($t->{custom_depfile} || {})->{$out}) {
                my $abs_df = $df =~ m{^/} ? $df : "$build_dir/$df";
                push @deps, grep { !$seen{$_}++ && -f $_ } _parse_cc_depfile($abs_df)
                    if -f $abs_df;
            }
            my $key = "$makefile_key\t$out";
            next if ($fixed_rule->{$key} // '') =~ /\S/;
            $fixed_deps->{$key} = \@deps;
            $fixed_rule->{$key} = $c->{recipe};
            push @custom_outputs, $out;
            # objects name a generated source by its absolute path
            next if $out =~ m{^/};
            my $abs_key = "$makefile_key\t$build_dir/$out";
            next if exists $fixed_rule->{$abs_key} || exists $fixed_deps->{$abs_key};
            $fixed_deps->{$abs_key} = [$out];
            $fixed_rule->{$abs_key} = '';
        }

        # Build link rule
        if ($t->{link_cmd}) {
            # Determine output file from link command
            my $output;
            my $link = $t->{link_cmd};
            if ($link =~ /\bar\b.*?\s(\S+\.a)\b/) {
                $output = $1;
            } elsif ($link =~ /-o\s+(\S+)/) {
                $output = $1;
            }

            if ($output) {
                # Qualify output with rel_dir, objects are already build_dir-relative
                my $qualified_output = $rel_dir ne '.' ? "$rel_dir/$output" : $output;
                # src/../bin/openroad is bin/openroad (RUNTIME_OUTPUT_DIRECTORY)
                1 while $qualified_output =~ s{(^|/)(?!\.\.(?:/|$))[^/]+/\.\.(?:/|$)}{$1};
                $target_output{$name} = $qualified_output;

                my $dep_key = "$makefile_key\t$qualified_output";
                # Objects are already build_dir-relative — don't add rel_dir again
                $fixed_deps->{$dep_key} = [@{$t->{objects}}];

                # link.txt is written to run in the target's binary dir (its
                # paths, e.g. ../libz.a, are relative to it), so run it there,
                # as cmake's build.make does with `cd <dir> && ...`.
                my $link_cmd = $t->{link_cmd};
                if ($rel_dir ne '.') {
                    $link_cmd = join("\n", map { /\S/ ? "cd $abs_dir && $_" : $_ }
                                           split /\n/, $link_cmd);
                }
                $fixed_rule->{$dep_key} = $link_cmd;
            }
        }
    }

    # Add inter-target dependencies (library depends on other libraries)
    for my $name (keys %$target_deps) {
        my $output = $target_output{$name} or next;
        my $dep_key = "$makefile_key\t$output";
        my $existing = $fixed_deps->{$dep_key} // [];

        for my $dep_name (@{$target_deps->{$name}}) {
            my $dep_output = $target_output{$dep_name};
            next unless $dep_output;
            # Add as order-only dep (must exist, doesn't trigger rebuild)
            push @$existing, $dep_output unless grep { $_ eq $dep_output } @$existing;
        }
        $fixed_deps->{$dep_key} = $existing;
    }

    # add_custom_target targets (no output of their own): `smak <name>`
    # makes what build.make's <name> rule names, after the targets it
    # depends on
    my %utility;
    for my $name (sort keys %$targets) {
        my $t = $targets->{$name};
        next if exists $target_output{$name} || !$t->{utility_deps};
        my $key = "$makefile_key\t$name";
        next if exists $fixed_rule->{$key} || exists $fixed_deps->{$key};
        $utility{$name} = 1;
        _declare_phony($makefile_key, $name);
        $fixed_deps->{$key} = [@{$t->{utility_deps}}];
        $fixed_rule->{$key} = '';
    }
    for my $name (sort keys %utility) {
        my $deps = $fixed_deps->{"$makefile_key\t$name"};
        for my $d (@{$target_deps->{$name} || []}) {
            my $dd = $target_output{$d} // ($utility{$d} ? $d : undef);
            push @$deps, $dd if defined $dd && !grep { $_ eq $dd } @$deps;
        }
    }

    # cmake makes a target's custom outputs (its depend rule) and the
    # targets it depends on before compiling it (Makefile2: depend, then
    # build).  Here each object waits, order-only, for its target's custom
    # outputs and for those of the targets it depends on, directly or not,
    # custom targets included; their libraries stay prerequisites of the
    # link only, so compiles still run side by side.
    my %closure;
    my $deps_of;
    $deps_of = sub {
        my ($n, $seen) = @_;
        for my $d (@{$target_deps->{$n} || []}) {
            next if $seen->{$d}++;
            $deps_of->($d, $seen);
        }
        return $seen;
    };
    for my $name (sort keys %$targets) {
        my $t = $targets->{$name};
        next unless @{$t->{sources} || []};
        my %seen;
        my @pre = @{$t->{pre} || []};
        for my $d (sort keys %{$deps_of->($name, {})}) {
            push @pre, @{($targets->{$d} || {})->{pre} || []};
            push @pre, $d if $utility{$d};
        }
        @pre = grep { !$seen{$_}++ } @pre;
        next unless @pre;
        (my $tdir_rel = $t->{dir}) =~ s{^\Q$build_dir\E/}{};
        my $pre_key = "$makefile_key\t$tdir_rel/smak-pre";
        next if exists $fixed_rule->{$pre_key} || exists $fixed_deps->{$pre_key};
        $fixed_deps->{$pre_key} = \@pre;
        $fixed_rule->{$pre_key} = '';
        _declare_phony($makefile_key, "$tdir_rel/smak-pre");
        for my $s (@{$t->{sources}}) {
            my $ok = "$makefile_key\t$s->{obj}";
            push @{$Smak::fixed_order_only{$ok}}, "$tdir_rel/smak-pre"
                unless grep { $_ eq "$tdir_rel/smak-pre" } @{$Smak::fixed_order_only{$ok} || []};
        }
    }

    # Build top-level 'all' target
    my @all_outputs;
    for my $name (sort keys %target_output) {
        push @all_outputs, $target_output{$name};
    }
    # custom targets in ALL
    push @all_outputs, grep { $info_in_all->{$_} } sort keys %utility;
    if (@all_outputs) {
        my $dep_key = "$makefile_key\tall";
        $fixed_deps->{$dep_key} = \@all_outputs;
        $fixed_rule->{$dep_key} = '';  # no recipe — just deps
        # cmake's Makefile starts with `default_target: all`, the goal make
        # reports as the default (smak-buildtest's server mode asks for it)
        unless (exists $fixed_rule->{"$makefile_key\tdefault_target"}) {
            $fixed_deps->{"$makefile_key\tdefault_target"} = ['all'];
            $fixed_rule->{"$makefile_key\tdefault_target"} = '';
        }
    }

    # Target names, as the generated Makefile has them: `make xycecinterface`
    # builds utils/XyceCInterface/libxycecinterface.so with the targets it
    # depends on.  <name>/fast builds the target alone, as cmake's
    # `$(MAKE) -f CMakeFiles/<name>.dir/build.make CMakeFiles/<name>.dir/build`
    # does: its objects, then the link when the output is missing or older
    # than a file of its own (objects, link.txt) or another target's output
    # it links.  Those other outputs are not made: a missing one stops it,
    # as make stops ("No rule to make target").  The objects are found by
    # find in the target's directory, not listed: one shell argument holds
    # at most 128K.
    my $sq = sub { my $s = shift; $s =~ s/'/'\\''/g; "'$s'" };
    for my $name (sort keys %target_output) {
        my $output = $target_output{$name};
        my $out_key = "$makefile_key\t$output";
        for my $alias ($name, "$name/fast") {
            next if $alias eq $output;
            my $dep_key = "$makefile_key\t$alias";
            next if exists $fixed_rule->{$dep_key} || exists $fixed_deps->{$dep_key};
            my $tdir = $targets->{$name}{dir} // '';
            if ($alias eq $name || !defined $fixed_rule->{$out_key} || $tdir eq '') {
                $fixed_deps->{$dep_key} = [$output];
                $fixed_rule->{$dep_key} = '';
                next;
            }
            (my $tdir_rel = $tdir) =~ s{^\Q$build_dir\E/}{};
            my $own = sub { index($_[0], "$tdir_rel/") == 0 || index($_[0], "$tdir/") == 0 };
            my @all = @{$fixed_deps->{$out_key} // []};
            my @objs = grep { $own->($_) } @all;
            my @other = grep { !$own->($_) } @all;
            my $o = $sq->($output);
            # (no '$' of its own: smak does not take '$$' out of these rules)
            my $recipe = '@';
            $recipe .= join('', map {
                    "[ -e " . $sq->($_) . " ] || { echo "
                    . $sq->("smak: *** No rule to make target '$_', needed by '$output'.  Stop.")
                    . " >&2; exit 2; }; " } @other);
            $recipe .= "if [ ! -e $o ]"
                . join('', map { " || [ " . $sq->($_) . " -nt $o ]" } @other)
                . " || [ -n \"`find -H " . $sq->($tdir_rel) . " -newer $o -type f"
                . " \\( -name '*.o' -o -name '*.obj' -o -name link.txt \\) -print -quit`\" ]; then "
                . join(' && ', map { "printf '%s\\n' " . $sq->($_) . " && ( $_ )" }
                                   grep { /\S/ } split /\n/, $fixed_rule->{$out_key})
                . '; fi';
            $fixed_deps->{$dep_key} = \@objs;
            $fixed_rule->{$dep_key} = $recipe;
        }
    }

    # CMake's special targets.  The generated Makefile provides these on top
    # of the per-target build rules; reading the metadata instead of the
    # Makefile lost them, so `smak install` silently did nothing (Trilinos
    # for Xyce, 2026-09-05).  Same recipes cmake emits:
    #   install:        preinstall(all) ; cmake -P cmake_install.cmake
    #   install/fast:   no deps          ; cmake -P cmake_install.cmake
    #   install/local:  -DCMAKE_INSTALL_LOCAL_ONLY=1
    #   install/strip:  -DCMAKE_INSTALL_DO_STRIP=1
    #   test:           ctest --force-new-ctest-process
    #   clean:          remove every object and output smak knows about
    my $cmake = $cmake_info->{cmake_command} // 'cmake';
    my $cd = "cd $build_dir && ";
    my %special = (
        'install'       => [['all'], "${cd}$cmake -P cmake_install.cmake"],
        'install/fast'  => [[],      "${cd}$cmake -P cmake_install.cmake"],
        'install/local' => [['all'], "${cd}$cmake -DCMAKE_INSTALL_LOCAL_ONLY=1 -P cmake_install.cmake"],
        'install/strip' => [['all'], "${cd}$cmake -DCMAKE_INSTALL_DO_STRIP=1 -P cmake_install.cmake"],
        'preinstall'    => [['all'], ''],
    );
    my $ctest = $cmake;
    $ctest =~ s{cmake([^/]*)$}{ctest$1};
    $special{'test'} = [[], "${cd}$ctest --force-new-ctest-process"] if -x $ctest;
    if (-f "$build_dir/cmake_install.cmake") {
        for my $name (sort keys %special) {
            my $dep_key = "$makefile_key\t$name";
            next if exists $fixed_rule->{$dep_key};     # a real rule wins
            $fixed_deps->{$dep_key} = $special{$name}[0];
            $fixed_rule->{$dep_key} = $special{$name}[1];
        }
    }
    my @clean_files;
    for my $name (sort keys %$targets) {
        push @clean_files, map { m{^/} ? $_ : "$build_dir/$_" } @{$targets->{$name}{objects} // []};
    }
    push @clean_files, map { "$build_dir/$_" } values %target_output;
    push @clean_files, map { m{^/} ? $_ : "$build_dir/$_" } @custom_outputs;
    if (@clean_files && !exists $fixed_rule->{"$makefile_key\tclean"}) {
        $fixed_deps->{"$makefile_key\tclean"} = [];
        $fixed_rule->{"$makefile_key\tclean"} = "rm -f " . join(' ', @clean_files);
    }

    return \%target_output;
}

# A target smak is to treat as phony (as .PHONY: names it): run once a
# build, and done for what waits on it (order-only prerequisites included)
sub _declare_phony {
    my ($makefile_key, $name) = @_;
    my $list = ($Smak::pseudo_deps{"$makefile_key\t.PHONY"} //= []);
    push @$list, $name unless grep { $_ eq $name } @$list;
}

# One-shot: detect, parse, and generate rules for a CMake build dir.
# Returns true if it was a CMake project and rules were generated.
sub try_cmake_project {
    my ($dir, $fixed_deps, $fixed_rule, $MV, $makefile_key) = @_;

    return 0 unless is_cmake_build_dir($dir);

    my $info = parse_cmake_build($dir);
    my $n_targets = scalar keys %{$info->{targets}};
    my $n_sources = 0;
    for my $t (values %{$info->{targets}}) {
        $n_sources += scalar @{$t->{sources}};
    }

    print STDERR "SmakCMake: $dir — $n_targets targets, $n_sources sources\n"
        if $ENV{SMAK_DEBUG};

    generate_smak_rules($info, $fixed_deps, $fixed_rule, $MV, $makefile_key);
    return 1;
}

1;
