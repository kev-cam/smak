#!/usr/bin/perl
use strict;
use warnings;
use Getopt::Long qw(:config no_ignore_case);   # -s/-S, -r/-R, -e/-E ... differ
use FindBin qw($RealBin);
use File::Path qw(make_path);
use File::Spec;
use Cwd qw(abs_path);
use POSIX qw(strftime);
use Time::HiRes qw(time);
use lib $RealBin;
use Smak qw(:all);
use SmakCMake;
use SmakCMakeInterp;

# -cmake-script <opts> <script.cmake>: cmake -P emulation. Lets the bundled
# cmake fallback be removed entirely while still supporting build-time
# scripts (e.g., Xyce's BuildTimeStamp.cmake).
if (@ARGV && $ARGV[0] eq '-cmake-script') {
    shift @ARGV;
    my %initial_vars;
    my $script_file;
    while (@ARGV) {
        my $a = shift @ARGV;
        if ($a eq '-D') {
            my $kv = shift @ARGV; next unless defined $kv;
            $initial_vars{$1} = $2 if $kv =~ /^([^=]+)(?::[^=]+)?=(.*)$/;
        } elsif ($a =~ /^-D(.+)$/) {
            $initial_vars{$1} = $2 if $1 =~ /^([^=]+)(?::[^=]+)?=(.*)$/;
        } elsif (!defined $script_file && $a !~ /^-/) {
            $script_file = $a;
        }
    }
    die "Usage: smak -cmake-script [-D var=val ...] <script.cmake>\n"
        unless defined $script_file && -f $script_file;
    SmakCMakeInterp::run_script($script_file, \%initial_vars);
    exit 0;
}

# Check for -cmake option early. Runs SmakCMakeInterp to see how far it
# gets and what commands it doesn't know, then falls through to the real
# cmake binary so the build still succeeds while we collect gaps.
# Use -cmake-interp-only to run the interpreter alone (no fallback).
if (@ARGV && ($ARGV[0] eq '-cmake'
           || $ARGV[0] eq '-cmake-interp-only'
           || $ARGV[0] eq '-cmake-passthrough')) {
    my $mode = shift @ARGV;
    my $interp_only = ($mode eq '-cmake-interp-only');
    my $passthrough = ($mode eq '-cmake-passthrough');

    # Parse cmake-style args enough to find source dir, -S, -B, -D, -C.
    my (@cache_files, @defines, $source_dir, $build_dir, @passthrough);
    my @args = @ARGV;
    while (@args) {
        my $a = shift @args;
        if ($a eq '-C') { push @cache_files, shift(@args); }
        elsif ($a =~ /^-C(.+)$/) { push @cache_files, $1; }
        elsif ($a eq '-D') { push @defines, shift(@args); }
        elsif ($a =~ /^-D(.+)$/) { push @defines, $1; }
        elsif ($a eq '-S') { $source_dir = shift(@args); }
        elsif ($a =~ /^-S(.+)$/) { $source_dir = $1; }
        elsif ($a eq '-B') { $build_dir = shift(@args); }
        elsif ($a =~ /^-B(.+)$/) { $build_dir = $1; }
        elsif ($a =~ /^-/) { push @passthrough, $a; }
        else {
            if (!defined $source_dir) { $source_dir = $a; }
            else { push @passthrough, $a; }
        }
    }
    $source_dir //= '.';
    $build_dir  //= '.';

    if ($passthrough) {
        # Explicit passthrough: skip the interp, use the real cmake binary.
        $ENV{SMAK_CMAKE_REAL} = 1;
        exec('cmake', @ARGV);
        die "Failed to execute cmake: $!\n";
    }

    # Seed initial cache (-C files) and -D defines.
    my %initial_vars;
    for my $d (@defines) {
        next unless $d =~ /^([^=]+)(?::[^=]+)?=(.*)$/;
        $initial_vars{$1} = $2;
    }

    my ($interp_ok, $state, $ntargets, $ntests, @unknowns);
    my $nerrors = 0;
    $interp_ok = eval {
        my $source_abs = File::Spec->rel2abs($source_dir);
        my $build_abs  = File::Spec->rel2abs($build_dir);
        die "no CMakeLists.txt at $source_abs\n" unless -f "$source_abs/CMakeLists.txt";
        print STDERR "SmakCMakeInterp: parsing $source_abs/CMakeLists.txt\n";
        $state = SmakCMakeInterp::interpret_project($source_abs, $build_abs,
                                                    \%initial_vars, \@cache_files);
        @unknowns = $state->{unknown_commands} ? @{$state->{unknown_commands}} : ();
        $ntargets = scalar keys %{ $state->{targets} // {} };
        $ntests   = scalar keys %{ $state->{tests}   // {} };
        $nerrors  = $state->{config_errors} // 0;
        1;
    };
    if (!$interp_ok) {
        print STDERR "SmakCMakeInterp: parse failed: $@";
    } else {
        my %seen;
        my @uniq = grep { !$seen{$_}++ } @unknowns;
        if (@uniq) {
            print STDERR "SmakCMakeInterp: unknown commands (",
                         scalar(@uniq), " unique, ", scalar(@unknowns), " total):\n";
            print STDERR "  $_\n" for sort @uniq;
        }
        print STDERR "SmakCMakeInterp: targets: $ntargets\n";
        print STDERR "SmakCMakeInterp: tests: $ntests\n" if $ntests;
        print STDERR "SmakCMakeInterp: configure errors: $nerrors\n" if $nerrors;
        if ($ntargets && $ENV{SMAK_CMAKE_DEBUG}) {
            print STDERR "  $_\n" for sort keys %{$state->{targets}};
        }
    }

    # Generate build artifacts (CMakeCache.txt, CMakeFiles/*.dir/*) so
    # smak's regular path can drive the compile with no real cmake involved.
    # Also generate CTestTestfile.cmake for test-only projects.
    my $gen_ok = 0;
    if ($interp_ok && ($ntargets > 0 || $ntests > 0)) {
        $gen_ok = eval { SmakCMakeInterp::generate_makefiles($state); 1 };
        if (!$gen_ok) {
            print STDERR "SmakCMakeInterp: generator failed: $@";
        } else {
            print STDERR "SmakCMakeInterp: generated build artifacts in ",
                         $state->{build_dir}, "\n";
        }
    }

    # A configure error (FATAL_ERROR/SEND_ERROR, REQUIRED package not found)
    # fails the configure as in cmake; the artifacts are kept for debugging.
    if ($interp_only) {
        exit(($interp_ok && !$nerrors && ($ntargets == 0 || $gen_ok)) ? 0 : 1);
    }

    # Success path: no real cmake needed.
    if ($interp_ok && $gen_ok && !$nerrors) {
        exit 0;
    }

    # Fallback: the interp/generator couldn't handle this project. Use the
    # real cmake binary so the build still works while we collect gaps.
    # SMAK_CMAKE_REAL prevents the smak-cmake.pl wrapper from re-entering
    # the interp when `cmake` on PATH is the wrapper itself (infinite loop).
    print STDERR "SmakCMakeInterp: falling back to real cmake\n";
    $ENV{SMAK_CMAKE_REAL} = 1;
    exec('cmake', @ARGV);
    die "Failed to execute cmake: $!\n";
}

my $makefile;  # default chosen after -C, like GNU make
my $debug = 0;
my $help = 0;
my $version = 0;
my $script_file = '';
my $report = 0;
my $report_dir = '';
my $log_fh;
my $dry_run = 0;
my $silent = 0;
my $yes = 0;  # Auto-answer yes to prompts
my $jobs = 0;  # Number of parallel jobs (default: 0 => sequential)
my $jobs_specified = 0;  # Track if -j was explicitly specified
my $cli = 0;  # CLI mode (interactive shell)
my $verbose = 0;  # Verbose mode - show smak-specific messages
my $directory = '';  # Directory to change to before running (-C option)
my $ssh_host = '';  # SSH host for remote workers ('fuse' = auto-detect from df)
my $remote_cd = '';  # Remote directory for SSH workers
my $local_workers;   # Explicit local worker count (undef = auto)
my $norc = 0;  # Skip reading .smak.rc files
my $retries;  # Max retry count for failed jobs (undef = auto-detect based on -j)
my $check = '';  # Check mode - validate smak -n matches make -n ('' = off, '1' = on, 'quiet' = quiet)
my $test = '';   # Test mode - full regression: -test=clean,all (target1=clean, target2=build)
my $keep_going = 0;  # Keep going after failures (like make -k)
my $fail_fast = 0;   # Abort the run after N job failures (0 = disabled)
my $test_worker = 0;  # Test worker protocol mode

# Check for -norc early (before reading .smak.rc)
for my $arg (@ARGV) {
    if ($arg eq '-norc' || $arg eq '--norc') {
        $norc = 1;
        last;
    }
}

# Read .smak.rc if it exists (before any other configuration)
# Priority: SMAK_RCFILE env var, then search upward for .smak.rc, then ~/.smak.rc
my $smakrc = '';
if (!$norc) {
    # Check for SMAK_RCFILE environment variable first
    if ($ENV{SMAK_RCFILE}) {
        $smakrc = $ENV{SMAK_RCFILE};
    } else {
        # Search upward from current directory for .smak.rc
        my $dir = abs_path('.');
        while (1) {
            my $rc = File::Spec->catfile($dir, '.smak.rc');
            if (-f $rc) {
                $smakrc = $rc;
                last;
            }

            # Move to parent directory
            my $parent = File::Spec->catdir($dir, File::Spec->updir());
            $parent = abs_path($parent);

            # Stop if we've reached the root
            last if $parent eq $dir;
            $dir = $parent;
        }

        # Fall back to ~/.smak.rc if no .smak.rc found in directory tree
        if (!$smakrc && $ENV{HOME} && -f "$ENV{HOME}/.smak.rc") {
            $smakrc = "$ENV{HOME}/.smak.rc";
        }
    }
}

my $reconnect = 0;
my $kill_old_js = 0;

# Whitelist of allowed variable names for 'set' command
# Values map to the qualified Perl variable name (undef = use local $name)
my %allowed_vars = (
    jobs => undef,
    verbose => undef,
    silent => undef,
    dry_run => undef,
    makefile => undef,
    directory => undef,
    ssh_host => undef,
    remote_cd => undef,
    cli => undef,
    yes => undef,
    reconnect => undef,      # Special: reconnect to existing job server
    kill_old_js => undef,    # Special: kill old job server before reconnecting
    job_server_idle_timeout => 'Smak::job_server_idle_timeout',  # Idle timeout in seconds (0 = no timeout, default 600)
);

if ($smakrc && -f $smakrc) {
    if (open(my $rc_fh, '<', $smakrc)) {
        my $line_num = 0;
        while (my $line = <$rc_fh>) {
            $line_num++;
            chomp $line;
            # Skip comments and empty lines
            next if $line =~ /^\s*#/ || $line =~ /^\s*$/;

            # Handle 'set name = value' command
            if ($line =~ /^\s*set\s+(\w+)\s*=\s*(.+?)\s*$/) {
                my ($name, $value) = ($1, $2);

                # Check if variable is allowed
                unless (exists $allowed_vars{$name}) {
                    warn "$smakrc:$line_num: Unknown variable '$name' (not in whitelist)\n";
                    next;
                }

                # Translate to Perl assignment
                my $qual_name = $allowed_vars{$name} // $name;
                my $perl_code = "\$$qual_name = $value";
                eval $perl_code;
                if ($@) {
                    warn "$smakrc:$line_num: $@";
                }
                next;
            }

            # Otherwise execute as Perl code
            eval $line;
            warn "$smakrc:$line_num: $@" if $@;
        }
        close($rc_fh);
    } else {
        warn "Warning: Cannot read $smakrc: $!\n";
    }
}

# Handle special reconnect and kill_old_js options
if ($reconnect || $kill_old_js) {
    my $connect_file = '.smak.connect';

    if (-l $connect_file || -f $connect_file) {
        # Read port file
        if (open(my $port_fh, '<', $connect_file)) {
            my $observer_port = <$port_fh>;
            my $master_port = <$port_fh>;
            my ($owner) = map { /^owner (\d+)/ ? $1 : () } <$port_fh>;
            close($port_fh);

            if ($observer_port && $master_port) {
                chomp($observer_port, $master_port);

                # If kill_old_js is set, try to shutdown old server -- unless
                # the smak that started it is still running: .smak.connect is
                # per directory, and parallel runs there (the regression
                # suite's test/, with `set kill_old_js = 1`) shut down each
                # other's live servers ("connection lost during worker startup").
                if ($kill_old_js && $owner && $owner != $$ && kill(0, $owner)) {
                    warn "Not shutting down job server of running smak $owner\n" if $ENV{SMAK_DEBUG};
                } elsif ($kill_old_js) {
                    my $shutdown_socket = IO::Socket::INET->new(
                        PeerHost => '127.0.0.1',
                        PeerPort => $master_port,
                        Proto    => 'tcp',
                        Timeout  => 2,
                    );
                    if ($shutdown_socket) {
                        print $shutdown_socket "SHUTDOWN\n";
                        # Read ack with timeout to avoid deadlock
                        my $rin = '';
                        vec($rin, fileno($shutdown_socket), 1) = 1;
                        if (select(my $rout = $rin, undef, undef, 3)) {
                            my $ack = <$shutdown_socket>;
                        }
                        close($shutdown_socket);
                        print "Shutdown old job server\n" if $verbose;
                        # Wait a moment for shutdown to complete
                        select(undef, undef, undef, 0.5);
                    }
                }

                # If reconnect is set, try to connect to existing server
                if ($reconnect && !$kill_old_js) {
                    use IO::Socket::INET;
                    my $test_socket = IO::Socket::INET->new(
                        PeerHost => '127.0.0.1',
                        PeerPort => $master_port,
                        Proto    => 'tcp',
                        Timeout  => 2,
                    );
                    if ($test_socket) {
                        close($test_socket);
                        # Set jobs to non-zero to indicate parallel mode
                        # The actual connection will happen later via start_job_server
                        $jobs = 1 unless $jobs;
                        $Smak::job_server_master_port = $master_port;
                        $Smak::reconnect_port = $master_port;
                        print "Reconnecting to existing job server (port $master_port)\n" if $verbose;
                    } else {
                        warn "Cannot connect to job server at port $master_port (may have already exited)\n";
                    }
                }
            }
        }
    } elsif ($reconnect && $ENV{SMAK_VERBOSE}) {
        warn "Cannot reconnect: .smak.connect not found\n";
    }
}

# $(MAKELEVEL): 0 at the top, one more in each sub-make (whose messages
# say smak[N]:). Recipes and $(shell) see the next level.
{
    my $l = $ENV{MAKELEVEL} // '';
    $Smak::makelevel = $l =~ /^\d+$/ ? $l : 0;
    $Smak::MKP = $Smak::makelevel ? "smak[$Smak::makelevel]" : 'smak';
    $ENV{MAKELEVEL} = $Smak::makelevel + 1;
}

# Detect recursive invocation early to prevent USR_SMAK_OPT from enabling parallel builds
my $is_recursive = 0;
if (defined $ENV{SMAK_RECURSION_LEVEL}) {
    $is_recursive = 1;
    $ENV{SMAK_RECURSION_LEVEL}++;
} else {
    $ENV{SMAK_RECURSION_LEVEL} = 0;
}

# Parse environment variable options first (skip if recursive to avoid deadlock)
# GNU make options that recursive makefiles pass around and that need no
# action from smak (output decoration, builtin-rule toggles, load limits).
# Accepting them keeps `$(MAKE) --no-print-directory -C lib` and friends working.
# GNU make switches given on the command line go into $(MAKEFLAGS) (not
# those from USR_SMAK_OPT, smak's own defaults).
my $record_switches = 0;
sub gsw {
    my ($name, $arg) = @_;
    return unless $record_switches;
    my $s = $Smak::SWITCH_BY_NAME{$name} or return;
    $arg = $Smak::SWITCH_NOARG{$name} if defined $arg && $arg eq '' && exists $Smak::SWITCH_NOARG{$name};
    Smak::set_switch($s, $arg, 'cmd');
}
sub gnu_make_compat_options {
    my %o;
    # switches with nothing more to do here
    for my $spec ('w|print-directory', 'no-print-directory', 'r|no-builtin-rules',
                  'R|no-builtin-variables', 'warn-undefined-variables', 'e|environment-overrides',
                  'i|ignore-errors', 't|touch', 'q|question', 'B|always-make', 'd',
                  'L|check-symlink-times', 'p|print-data-base', 'b', 'm', 'trace') {
        my ($name) = $spec =~ /^([^|]+)/;
        $o{$spec} = sub { gsw($name) };
    }
    for my $spec ('l|load-average|max-load:s', 'O|output-sync:s', 'debug:s', 'shuffle:s',
                  'I|include-dir=s', 'W|what-if|new-file|assume-new=s', 'o|old-file|assume-old=s',
                  'E|eval=s', 'sync-mutex=s', 'jobserver-style=s', 'temp-stdin=s') {
        my ($name) = $spec =~ /^([^|:=]+)/;
        $o{$spec} = sub { gsw($name, $_[1]) };
    }
    $o{'jobserver-auth|jobserver-fds=s'} = sub { };
    $o{'S|no-keep-going|stop'} = sub { $keep_going = 0; gsw('S') };
    $o{'no-silent'} = sub { $silent = 0; gsw('no-silent') };
    return %o;
}

# GNU make's short options may be bundled and take their argument attached:
# `-sf make.mk`, `-kj4`, `-fFILE`, `-Cdir`, `-j8` (GNU make's own test suite
# runs `$MAKE -sf x.mk`). Getopt::Long's bundling mode would break smak's own
# one-dash words (-cli, -norc, -Kd, -test ...), so such a bundle is split
# here into separate options; a word that is one of smak's options is kept.
sub split_gnu_short_options {
    my @in = @_;
    my %own = map { $_ => 1 } qw(Kd Kdebug Kh Khelp Ks Kscript Kreport help version
        yes fail-fast cli verbose ssh cd local-workers norc scanner retries check
        test no-builtins test-worker file makefile directory jobs silent quiet
        keep-going stop);
    my %own_arg = map { $_ => 1 } qw(Ks Kscript ssh cd local-workers scanner
        retries test file makefile directory);
    my %needs_arg = map { $_ => 1 } qw(C E f I o W);     # -f FILE / -fFILE
    my %opt_arg   = map { $_ => 1 } qw(j l O);           # -j / -j4
    my $flags = 'bBdehikLmnpqrRsStvw';
    my @out;
    while (@in) {
        my $a = shift @in;
        if ($a eq '--') { push @out, $a, @in; last; }
        if ($a !~ /^-([^-].*)$/s) { push @out, $a; next; }
        my $w = $1;
        (my $name = $w) =~ s/=.*//s;
        if ($own{$name}) {
            push @out, $a;
            push @out, shift @in if $own_arg{$name} && $w !~ /=/ && @in;
            next;
        }
        # only a word made of GNU make short options is a bundle
        my @parts;
        my $i = 0;
        my $ok = 1;
        while ($i < length $w) {
            my $c = substr($w, $i, 1);
            if ($needs_arg{$c}) {
                my $rest = substr($w, $i + 1);
                push @parts, "-$c", ($rest ne '' ? $rest : (@in ? shift @in : ()));
                $i = length $w;
            } elsif ($opt_arg{$c}) {
                my $rest = substr($w, $i + 1);
                if ($c eq 'O') { push @parts, $rest ne '' ? "-O=$rest" : '-O'; $i = length $w; }
                else {
                    my ($n) = $c eq 'l' ? $rest =~ /^([\d.]*)/ : $rest =~ /^(\d*)/;   # -l2.5
                    push @parts, $n ne '' ? "-$c=$n" : "-$c";
                    $i += 1 + length $n;
                }
            } elsif (index($flags, $c) >= 0) {
                push @parts, "-$c";
                $i++;
            } else {
                $ok = 0;
                last;
            }
        }
        push @out, $ok ? @parts : $a;
    }
    return @out;
}

@ARGV = split_gnu_short_options(@ARGV);

if (defined $ENV{USR_SMAK_OPT} && !$is_recursive) {
    # Split the environment variable into arguments
    my @env_args = split_gnu_short_options(split(/\s+/, $ENV{USR_SMAK_OPT}));
    # Save original @ARGV
    my @saved_argv = @ARGV;
    # Process environment options
    @ARGV = @env_args;
    GetOptions(
        'f|file|makefile=s' => \$makefile,
        'C|directory=s' => \$directory,
        'Kd|Kdebug' => \$debug,
        'h|help|Kh|Khelp' => \$help,
        'v|version' => \$version,
        'Ks|Kscript=s' => \$script_file,
        'Kreport' => \$report,
        'n|just-print|dry-run|recon' => \$dry_run,
        's|silent|quiet' => \$silent,
        'yes' => \$yes,
        'j|jobs:i' => sub { $jobs = $_[1]; $jobs_specified = 1; },
        'k|keep-going' => \$keep_going,
        'fail-fast:i' => sub { $fail_fast = ($_[1] && $_[1] > 0) ? $_[1] : 1; },
        'cli' => \$cli,
        'verbose' => \$verbose,
        'ssh=s' => \$ssh_host,
        'cd=s' => \$remote_cd,
        'local-workers=i' => \$local_workers,
        'norc' => \$norc,
        'retries=i' => \$retries,
        'check:s' => sub { $check = $_[1] eq '' ? '1' : $_[1]; },
        'test=s' => \$test,
        'no-builtins' => sub { $Smak::no_builtins = 1; },
        gnu_make_compat_options(),
    );
    # Restore and append remaining command line args
    @ARGV = @saved_argv;
}

# GNU make: switches in the environment's GNUMAKEFLAGS and MAKEFLAGS count
# as given on the command line; the variable definitions after them are
# command-line variables, older than this command line's.
my @env_makeflags_rest;
for my $ev ('GNUMAKEFLAGS', 'MAKEFLAGS') {
    next unless defined $ENV{$ev} && $ENV{$ev} =~ /\S/;
    push @env_makeflags_rest, Smak::decode_makeflags($ENV{$ev}, 'cmd');
}
delete $ENV{GNUMAKEFLAGS};

# Parse command-line options (override environment)
my $scanner_paths;
$record_switches = 1;
my @makefile_opts;   # every -f: make reads them all, in order
GetOptions(
    'f|file|makefile=s' => sub { push @makefile_opts, "$_[1]" },
    'C|directory=s' => \$directory,
    'Kd|Kdebug' => \$debug,
    'h|help|Kh|Khelp' => \$help,
    'v|version' => \$version,
    'Ks|Kscript=s' => \$script_file,
    'Kreport' => \$report,
    'n|just-print|dry-run|recon' => sub { $dry_run = 1; gsw('n') },
    's|silent|quiet' => sub { $silent = 1; gsw('s') },
    'yes' => \$yes,
    'j|jobs:i' => sub { $jobs = $_[1]; $jobs_specified = 1; gsw('j', $_[1] || '') },
    'k|keep-going' => sub { $keep_going = 1; gsw('k') },
    'fail-fast:i' => sub { $fail_fast = ($_[1] && $_[1] > 0) ? $_[1] : 1; },
    'cli' => \$cli,
    'verbose' => \$verbose,
    'ssh=s' => \$ssh_host,
    'cd=s' => \$remote_cd,
    'local-workers=i' => \$local_workers,
    'norc' => \$norc,
    'scanner=s' => \$scanner_paths,
    'retries=i' => \$retries,
    'check:s' => sub { $check = $_[1] eq '' ? '1' : $_[1]; },
    'test=s' => \$test,
    'no-builtins' => sub { $Smak::no_builtins = 1; },
    'test-worker' => \$test_worker,
    gnu_make_compat_options(),
) or die "Error in command line arguments\n";
$record_switches = 0;

# Switches that came from MAKEFLAGS in the environment
$silent = 1 if Smak::switch_on('s') && !$silent;
$keep_going = $Smak::switch{k} if defined $Smak::switch{k};
$dry_run = 1 if Smak::switch_on('n');
# -jN inherited from a make above: not by a smak under a smak (it shares
# its job-master), nor once -j is given here
if (!$jobs_specified && !$is_recursive && defined $Smak::switch{j}) {
    $jobs = $Smak::switch{j} eq '' ? 'auto' : $Smak::switch{j};
    $jobs_specified = 1;
}

# Handle -j without number (unlimited jobs, use CPU count)
if (defined $jobs && $jobs eq "auto") {
    # Try to detect CPU count
    my $cpu_count = 1;
    if (-f '/proc/cpuinfo') {
        $cpu_count = `grep -c ^processor /proc/cpuinfo 2>/dev/null` || 1;
        chomp $cpu_count;
    }
    $jobs = $cpu_count;
}

# Default to -j1 for dry-run mode (unless -j was explicitly specified)
if ($dry_run && !$jobs_specified) {
    $jobs = 1;
}

# Set default retry count if not specified
# Default: 1 for parallel builds (-j > 0), 0 for sequential
if (!defined $retries) {
    $retries = ($jobs > 0) ? 1 : 0;
}

# Command-line variables: VAR=value, VAR:=value ... The inherited ones (in
# MAKEFLAGS after " -- ") come first so this invocation's own override them;
# they reach sub-makes through MAKEFLAGS again (Smak::define_makeflags).
my @targets;
for my $w (@env_makeflags_rest) {
    my @def = Smak::cmdline_var_def($w);
    Smak::set_cmd_var(@def) if @def;
}
for my $arg (@ARGV) {
    my @def = Smak::cmdline_var_def($arg);
    if (@def) {
        Smak::set_cmd_var(@def);
    } else {
        push @targets, $arg;   # Target name
    }
}
Smak::set_cmd_goals(@targets);   # $(MAKECMDGOALS)
Smak::define_makeflags();

if ($help) {
    print_help();
    exit 0;
}

if ($version) {
    print "GNU Make $Smak::GNU_MAKE_VERSION compatible: smak $Smak::VERSION\n",
          "Built for ", Smak::make_host(), "\n";
    exit 0;
}

# --test-worker: exercise the worker protocol and exit
# This spawns one built-in worker and runs the protocol test suite.
# Useful for verifying custom worker implementations.
if ($test_worker) {
    require IO::Socket::INET;
    require SmakWorker;

    # Create listener socket on random port
    my $server = IO::Socket::INET->new(
        LocalAddr => '127.0.0.1',
        LocalPort => 0,
        Proto     => 'tcp',
        Listen    => 1,
        ReuseAddr => 1,
    ) or die "Cannot create test server socket: $!\n";

    my $port = $server->sockport();
    print "Worker test server listening on 127.0.0.1:$port\n";

    # Fork a built-in worker
    my $worker_pid = fork();
    die "Cannot fork worker: $!\n" unless defined $worker_pid;
    if ($worker_pid == 0) {
        close($server);
        SmakWorker::run_worker('127.0.0.1', $port);
        exit 0;
    }

    # Accept the worker connection
    my $worker = $server->accept();
    die "Worker did not connect\n" unless $worker;
    $worker->autoflush(1);
    close($server);

    # Run tests
    my ($pass, $fail) = Smak::run_test_worker($worker);
    close($worker);
    waitpid($worker_pid, 0);

    exit($fail > 0 ? 1 : 0);
}

# Change directory if -C option is specified
if ($directory) {
    chdir($directory) or die "$Smak::MKP: *** $directory: $!.  Stop.\n";
}

# "Entering directory" / "Leaving directory": with -w, and by default in a
# sub-make or under -C unless -s or --no-print-directory (make prints them
# around its first and last output; here around the whole run).
my $entered_dir;
my $main_pid = $$;
if (!$help && !$version && !$cli
    && (defined $Smak::switch{w} ? $Smak::switch{w}
        : (!$silent && ($Smak::makelevel > 0 || $directory)))) {
    require Cwd;
    my $dir = Cwd::getcwd();
    if ($ENV{SMAK_JOB_SERVER}) {
        # relayed through the job-master (or printed below if that fails)
        @Smak::dir_msgs = ("$Smak::MKP: Entering directory '$dir'",
                           "$Smak::MKP: Leaving directory '$dir'");
    } else {
        $entered_dir = $dir;
        print "$Smak::MKP: Entering directory '$entered_dir'\n";
        STDOUT->flush();
    }
}
END {
    if (defined $entered_dir && $$ == $main_pid) {
        STDERR->flush();
        print "$Smak::MKP: Leaving directory '$entered_dir'\n";
    }
}

# -f - is the makefile on standard input (once); several -f are read in turn
if (@makefile_opts) {
    if ((grep { $_ eq '-' } @makefile_opts) > 1) {
        print STDERR "$Smak::MKP: *** Makefile from standard input specified twice.  Stop.\n";
        exit 2;
    }
    for my $mf (@makefile_opts) {
        next unless $mf eq '-';
        require File::Temp;
        my ($tfh, $tname) = File::Temp::tempfile('smakXXXXXX', TMPDIR => 1, UNLINK => 1);
        local $/;
        my $text = <STDIN>;
        print $tfh $text if defined $text;
        close($tfh);
        $mf = $tname;
    }
    $makefile = shift @makefile_opts;
    @Smak::extra_makefiles = @makefile_opts;
    for my $mf (@makefile_opts) {
        next if -e $mf;
        print STDERR "$Smak::MKP: $mf: No such file or directory\n",
                     "$Smak::MKP: *** No rule to make target '$mf'.  Stop.\n";
        exit 2;
    }
}
# GNU make looks for GNUmakefile, makefile and Makefile, in that order.
my $makefile_given = defined $makefile;
$makefile //= (grep { -f $_ } qw(GNUmakefile makefile Makefile))[0] // 'Makefile';
# No makefile, as GNU make says it: a named one that is missing is an error;
# with none found, goals given on the command line may still be made by the
# built-in rules (an empty makefile), and without goals there is nothing to do.
if (!-e $makefile && !-e 'CMakeCache.txt' && !$cli && $test eq '' && $check eq ''
    && !defined $scanner_paths && !$ssh_host) {   # -scanner, -ssh: no local makefile needed
    if ($makefile_given) {
        print STDERR "$Smak::MKP: $makefile: No such file or directory\n",
                     "$Smak::MKP: *** No rule to make target '$makefile'.  Stop.\n";
        exit 2;
    }
    unless (@targets) {
        print STDERR "$Smak::MKP: *** No targets specified and no makefile found.  Stop.\n";
        exit 2;
    }
    $makefile = '/dev/null';
}

# Handle -ssh=fuse option to auto-detect FUSE remote server
if ($ssh_host eq 'fuse') {
    my ($server, $remote_path) = Smak::get_fuse_remote_info('.');
    if (defined $server) {
        $ssh_host = $server;
        # Use remote path as default if -cd not specified
        $remote_cd = $remote_path unless $remote_cd;
        print "Detected FUSE mount: $server:$remote_path\n" if $verbose;
    } else {
        die "$Smak::MKP: -ssh=fuse specified but current directory is not on a FUSE filesystem\n";
    }
}

# Setup report directory if -Kreport is enabled
if ($report) {
    # Get project name from current directory
    use Cwd 'getcwd';
    my $cwd = getcwd();
    my $project_name = (split(/\//, $cwd))[-1];

    # Create date-stamped subdirectory in bugs directory where smak is located
    my $timestamp = strftime("%Y%m%d-%H%M%S", localtime);
    $report_dir = "$RealBin/bugs/$project_name-$timestamp";
    make_path($report_dir) or die "Cannot create report directory $report_dir: $!\n";

    # Open log file
    my $log_file = "$report_dir/build.log";
    open($log_fh, '>', $log_file) or die "Cannot open log file $log_file: $!\n";
    $log_fh->autoflush(1);

    # Enable report mode in the module
    set_report_mode(1, $log_fh);

    # Create smak.env file with environment variables for reproducing the build
    my $env_file = "$report_dir/smak.env";
    open(my $env_fh, '>', $env_file) or warn "Cannot create $env_file: $!\n";
    if ($env_fh) {
        print $env_fh "# Smak environment variables for bug report $timestamp\n";
        print $env_fh "# Source this file with: source smak.env\n\n";

        # Export smak-specific variables
        print $env_fh "export SMAK_INVOKED_AS='$ENV{SMAK_INVOKED_AS}'\n" if $ENV{SMAK_INVOKED_AS};
        print $env_fh "export SMAK_LAUNCHER='$ENV{SMAK_LAUNCHER}'\n" if $ENV{SMAK_LAUNCHER};

        # Export relevant build environment variables
        print $env_fh "export PATH='$ENV{PATH}'\n" if $ENV{PATH};
        print $env_fh "export SHELL='$ENV{SHELL}'\n" if $ENV{SHELL};
        print $env_fh "export USER='$ENV{USER}'\n" if $ENV{USER};
        print $env_fh "export HOME='$ENV{HOME}'\n" if $ENV{HOME};
        print $env_fh "export PWD='$ENV{PWD}'\n" if $ENV{PWD};

        # Export any USR_SMAK_OPT if set
        print $env_fh "export USR_SMAK_OPT='$ENV{USR_SMAK_OPT}'\n" if $ENV{USR_SMAK_OPT};

        close($env_fh);
    }

    # Copy Makefile(s) to bug directory for analysis
    use File::Copy;
    if (-f $makefile) {
        my $makefile_copy = "$report_dir/" . (split(/\//, $makefile))[-1];
        copy($makefile, $makefile_copy) or warn "Could not copy $makefile: $!\n";
    }

    # Capture directory listing for filesystem reconstruction
    my $listing_file = "$report_dir/directory-listing.txt";
    my $listing_pwd = $ENV{PWD} || `pwd`;
    chomp $listing_pwd;
    my $listing = `ls -lR . 2>&1`;
    open(my $listing_fh, '>', $listing_file) or warn "Cannot create $listing_file: $!\n";
    if ($listing_fh) {
        print $listing_fh "Directory listing from: $listing_pwd\n";
        print $listing_fh "=" x 50 . "\n\n";
        print $listing_fh $listing;
        close($listing_fh);
    }

    # Create tar file of Makefiles and source files for reconstruction
    my $tar_file = "$report_dir/files.tar";
    my @files_to_tar;

    # Always include the main Makefile if it exists
    push @files_to_tar, $makefile if -f $makefile;

    # Find other Makefiles and common source files
    my @patterns = qw(Makefile* makefile* *.mk *.make CMakeLists.txt);
    for my $pattern (@patterns) {
        my @found = glob($pattern);
        push @files_to_tar, @found;
    }

    # Parse Makefile(s) for include directives and add those files
    my @makefiles_to_scan = grep { -f $_ } @files_to_tar;
    my %processed_includes;
    while (@makefiles_to_scan) {
        my $mf = shift @makefiles_to_scan;
        next if $processed_includes{$mf}++;

        if (open(my $mf_fh, '<', $mf)) {
            while (my $line = <$mf_fh>) {
                # Match include and -include directives
                if ($line =~ /^-?include\s+(.+)/) {
                    my $inc = $1;
                    $inc =~ s/#.*$//;  # Remove comments
                    $inc =~ s/^\s+|\s+$//g;  # Trim whitespace

                    # Expand $(srcdir) and other simple variables
                    $inc =~ s/\$\(srcdir\)/./g;
                    $inc =~ s/\$\{srcdir\}/./g;

                    if (-f $inc) {
                        push @files_to_tar, $inc;
                        push @makefiles_to_scan, $inc;  # Recursively scan included files
                    }
                }
            }
            close($mf_fh);
        }
    }

    # Remove duplicates and non-existent files
    my %seen;
    @files_to_tar = grep { -f $_ && !$seen{$_}++ } @files_to_tar;

    # Create tar file if we have files to archive
    if (@files_to_tar) {
        my $files_list = join(' ', map { "'$_'" } @files_to_tar);
        system("tar -cf '$tar_file' $files_list 2>/dev/null");
        if (-f $tar_file && -s $tar_file) {
            # Create a list of archived files for reference
            my $tar_list = "$report_dir/files.txt";
            open(my $list_fh, '>', $tar_list);
            if ($list_fh) {
                print $list_fh "Files archived in files.tar:\n";
                print $list_fh join("\n", @files_to_tar) . "\n";
                close($list_fh);
            }
        }
    }

    # Print header to both terminal and log
    my $header = "=== SMAK BUILD REPORT ===\n" .
                 "Timestamp: $timestamp\n" .
                 "Makefile: $makefile\n" .
                 "Report directory: $report_dir\n" .
                 "=" x 50 . "\n\n";
    print STDOUT $header;
    print $log_fh $header;
}

sub print_help {
    print <<'HELP';
Usage: smak [options] [targets...]
   or: smak -cmake <cmake-args>

Options:
  -f, -file, -makefile FILE   Use FILE as a makefile (default: Makefile)
  -C, --directory DIR         Change to DIR before doing anything
  -n, --just-print            Print commands without executing (dry-run)
  --dry-run, --recon          Same as -n
  -s, --silent, --quiet       Don't print commands being executed
  -j, --jobs [N]              Run N jobs in parallel (default: 1, -j = CPU count)
  -k, --keep-going            Continue building other targets after a failure
  --fail-fast[=N]             Abort the run once N jobs have failed (default 1).
                              Overrides -k: keeps going below the threshold,
                              tears down at it. Use for long sweeps where a few
                              failures are tolerable but a pile-up means the
                              change is bad and the rest of the run is waste.
  -cli                        Enter CLI mode (interactive shell for building)
  -h, --help                  Display this help message
  --version                   Display version information and exit
  --yes                       Auto-answer yes to prompts (for -Kreport)
  -cmake                      Run cmake with remaining arguments (passthrough)
  -Kd, -Kdebug                Enter interactive debug mode
  -Ks, -Kscript FILE          Load and execute smak commands from FILE
  -Kreport                    Create verbose build log and run make-cmp
  --no-builtins               Disable built-in command optimization (for testing)
  --test-worker               Run worker protocol test suite and exit
  -scanner PATH[,PATH...]     Run as standalone file watcher (outputs CREATE/MODIFY/DELETE events)

Environment Variables:
  USR_SMAK_OPT                Options to prepend (e.g., "USR_SMAK_OPT=-Kd")

Examples:
  smak -n all                 Show what would be built without executing
  smak -s all                 Build silently without printing commands
  smak -cmake ..              Run cmake in parent directory
  smak -Ks fixes.smak all     Load fixes, then build target 'all'
  USR_SMAK_OPT='-Ks fixes.smak' smak target
  smak -Kreport all           Build with verbose logging to bugs directory
  smak -Kreport --yes all     Build with logging, auto-commit bug report

HELP
}

sub execute_script_file {
    my ($script_file, $depth) = @_;
    $depth ||= 0;

    # Prevent infinite recursion
    if ($depth >= 10) {
        print "Error: Maximum source nesting depth (10) exceeded\n";
        return;
    }

    unless (-f $script_file) {
        print "Error: File '$script_file' not found\n";
        return;
    }

    my $script_fh;
    unless (open($script_fh, '<', $script_file)) {
        print "Error: Cannot open '$script_file': $!\n";
        return;
    }

    my $line_num = 0;
    while (my $script_line = <$script_fh>) {
        $line_num++;
        chomp $script_line;

        # Skip comments and blank lines
        next if $script_line =~ /^\s*#/;
        next if $script_line =~ /^\s*$/;

        # Strip inline comments (but not in quoted strings)
        $script_line =~ s/(?<!\\)#.*$//;  # Remove # and everything after (unless escaped)
        $script_line =~ s/^\s+|\s+$//g;    # Trim whitespace

        next if $script_line eq '';  # Skip if empty after trimming

        # Display command being executed (if debug mode)
        print "[$script_file:$line_num] $script_line\n" if $ENV{SMAK_DEBUG};

        # Handle nested source commands
        if ($script_line =~ /^source\s+(.+)$/) {
            my $nested_file = $1;
            $nested_file =~ s/^\s+|\s+$//g;
            execute_script_file($nested_file, $depth + 1);
            next;
        }

        # Handle shell command escape (!)
        if ($script_line =~ /^!(.+)$/) {
            my $shell_cmd = $1;
            $shell_cmd =~ s/^\s+//;
            if (my $pid = open(my $cmd_fh, '-|', $shell_cmd . ' 2>&1')) {
                while (my $output = <$cmd_fh>) {
                    print $output;
                }
                close($cmd_fh);
                my $exit_code = $? >> 8;
                if ($exit_code != 0) {
                    print STDERR "[$script_file:$line_num] Command exited with code $exit_code\n";
                }
            } else {
                print STDERR "[$script_file:$line_num] Failed to execute command: $!\n";
            }
            next;
        }

        # Handle Perl eval command
        if ($script_line =~ /^eval\s+(.+)$/) {
            my $expr = $1;
            my $result = eval $expr;
            if ($@) {
                print "[$script_file:$line_num] Error: $@\n";
            } else {
                print "$result\n" if defined $result;
            }
            next;
        }

        # Parse and execute regular commands
        my @words = split(/\s+/, $script_line);
        my $cmd = shift @words;

        # Execute command (this is a simplified version - add more as needed)
        eval {
            if ($cmd eq 'build' || $cmd eq 'b') {
                if (defined $Smak::job_server_socket) {
                    if (@words == 0) {
                        my $default_target = get_default_target();
                        if (defined $default_target) {
                            print "Building default target: $default_target\n";
                            print $Smak::job_server_socket "BUILD:$default_target\n";
                            my $success = 0;
                            while (my $response = <$Smak::job_server_socket>) {
                                chomp $response;
                                last if $response eq 'BUILD_END';
                                if ($response eq 'BUILD_SUCCESS') {
                                    $success = 1;
                                } elsif ($response =~ /^BUILD_ERROR:(.+)$/) {
                                    print "Build failed: $1\n";
                                }
                            }
                            print "Build succeeded.\n" if $success;
                        }
                    } else {
                        foreach my $target (@words) {
                            print "Building target: $target\n";
                            print $Smak::job_server_socket "BUILD:$target\n";
                            my $success = 0;
                            while (my $response = <$Smak::job_server_socket>) {
                                chomp $response;
                                last if $response eq 'BUILD_END';
                                if ($response eq 'BUILD_SUCCESS') {
                                    $success = 1;
                                } elsif ($response =~ /^BUILD_ERROR:(.+)$/) {
                                    print "Build failed: $1\n";
                                }
                            }
                            print "Build succeeded.\n" if $success;
                        }
                    }
                } else {
                    print "Job server not running. Use 'start' to enable.\n";
                }
            } elsif ($cmd eq 'dirty') {
                cmd_dirty(\@words, $Smak::job_server_socket);
            } elsif ($cmd eq 'touch') {
                cmd_touch(\@words, $Smak::job_server_socket);
            } elsif ($cmd eq 'rm') {
                cmd_rm(\@words, $Smak::job_server_socket);
            } elsif ($cmd eq 'needs') {
                cmd_needs(\@words, $Smak::job_server_socket);
            } elsif ($cmd eq 'stale') {
                if (defined $Smak::job_server_socket) {
                    print $Smak::job_server_socket "LIST_STALE\n";
                    my $count = 0;
                    while (my $response = <$Smak::job_server_socket>) {
                        chomp $response;
                        last if $response eq 'STALE_END';
                        if ($response =~ /^STALE:(.+)$/) {
                            print "  $1\n";
                            $count++;
                        }
                    }
                    if ($count == 0) {
                        print "No stale targets (nothing needs rebuilding)\n";
                    } else {
                        my $target_label = $count == 1 ? "target" : "targets";
                        print "\n$count $target_label need rebuilding\n";
                    }
                } else {
                    print "Job server not running. Use 'start' to enable.\n";
                }
            } elsif ($cmd eq 'auto-retry') {
                # Create minimal state hash for cmd_auto_retry
                my %state = (socket => \$Smak::job_server_socket);
                Smak::cmd_auto_retry(\@words, {}, \%state);
            } elsif ($cmd eq 'ignore') {
                Smak::cmd_ignore(\@words, $Smak::job_server_socket);
            } elsif ($cmd eq 'assume') {
                Smak::cmd_assume(\@words, $Smak::job_server_socket);
            } elsif ($cmd eq 'reset') {
                Smak::cmd_reset(\@words, $Smak::job_server_socket);
            } elsif ($cmd eq 'rescan') {
                Smak::cmd_rescan(\@words, $Smak::job_server_socket, undef);
            } elsif ($cmd eq 'start') {
                my %state = (socket => \$Smak::job_server_socket, server_pid => \$Smak::job_server_pid);
                Smak::cmd_start(\@words, {}, \%state);
            } elsif ($cmd eq 'stop') {
                my %state = (socket => \$Smak::job_server_socket, server_pid => \$Smak::job_server_pid);
                Smak::cmd_stop(\@words, {}, \%state);
            } elsif ($cmd eq 'kill') {
                Smak::cmd_kill($Smak::job_server_socket);
            } elsif ($cmd eq 'restart') {
                Smak::cmd_restart(\@words, $Smak::job_server_socket, {});
            } elsif ($cmd eq 'add-rule') {
                # Parse: add-rule <target> : <deps> : <rule>
                if ($script_line =~ /^\s*add-rule\s+(.+?)\s*:\s*(.+?)\s*:\s*(.+)$/i) {
                    my ($target, $deps, $rule_text) = ($1, $2, $3);

                    # Handle escape sequences
                    $rule_text =~ s/\\n/\n/g;
                    $rule_text =~ s/\\t/\t/g;

                    # Ensure each line starts with a tab
                    $rule_text = join("\n", map { /^\t/ ? $_ : "\t$_" } split(/\n/, $rule_text));

                    Smak::add_rule($target, $deps, $rule_text);
                } else {
                    print "[$script_file:$line_num] Usage: add-rule <target> : <deps> : <rule>\n";
                }
            } elsif ($cmd eq 'mod-rule') {
                # Parse: mod-rule <target> : <rule>
                if ($script_line =~ /^\s*mod-rule\s+(.+?)\s*:\s*(.+)$/i) {
                    my ($target, $rule_text) = ($1, $2);

                    # Handle escape sequences
                    $rule_text =~ s/\\n/\n/g;
                    $rule_text =~ s/\\t/\t/g;

                    # Ensure each line starts with a tab
                    $rule_text = join("\n", map { /^\t/ ? $_ : "\t$_" } split(/\n/, $rule_text));

                    Smak::modify_rule($target, $rule_text);
                } else {
                    print "[$script_file:$line_num] Usage: mod-rule <target> : <rule>\n";
                }
            } elsif ($cmd eq 'mod-deps') {
                # Parse: mod-deps <target> : <deps>
                if ($script_line =~ /^\s*mod-deps\s+(.+?)\s*:\s*(.+)$/i) {
                    my ($target, $deps) = ($1, $2);
                    Smak::modify_deps($target, $deps);
                } else {
                    print "[$script_file:$line_num] Usage: mod-deps <target> : <deps>\n";
                }
            } elsif ($cmd eq 'del-rule') {
                # Parse: del-rule <target>
                if (@words >= 1) {
                    my $target = $words[0];
                    Smak::delete_rule($target);
                } else {
                    print "[$script_file:$line_num] Usage: del-rule <target>\n";
                }
            } elsif ($cmd eq 'save') {
                # Parse: save <filename>
                if (@words >= 1) {
                    my $filename = $words[0];
                    Smak::save_modifications($filename);
                } else {
                    print "[$script_file:$line_num] Usage: save <filename>\n";
                }
            } else {
                print "[$script_file:$line_num] Unknown command: $cmd\n";
            }
        };
        if ($@) {
            print "[$script_file:$line_num] Error executing command: $@\n";
        }
    }
    close($script_fh);
}


# Set dry-run mode if requested
if ($dry_run) {
    set_dry_run_mode(1);
    # Dry-run implies --no-builtins: no need to optimize command execution
    # when we're just printing commands (also keeps output closer to make -n)
    $Smak::no_builtins = 1;
    # Dry-run implies -j1: use job server with dry-worker
    # This ensures dry-run exercises the same code path as parallel builds
    # But only if -j wasn't explicitly specified (-j0 forces sequential)
    $jobs = 1 unless $jobs_specified;
}

# Set silent mode if requested
if ($silent) {
    set_silent_mode(1);
}

# Set number of parallel jobs
set_jobs($jobs);

# Set maximum retry count
set_max_retries($retries);

# Set keep-going mode (continue after failures)
set_keep_going($keep_going);

# Fail-fast: abort the run once N jobs have failed (bounded keep-going)
set_fail_fast($fail_fast);

# Set verbose mode via environment variable so Smak.pm can access it
# SMAK_DEBUG implies verbose mode, -cli defaults to wheel mode
if ($verbose || $ENV{SMAK_DEBUG}) {
    $ENV{SMAK_VERBOSE} = '1';
} elsif ($cli) {
    # CLI mode defaults to wheel mode
    $ENV{SMAK_VERBOSE} = '0'; # needs fixed !!!
} else {
    $ENV{SMAK_VERBOSE} = '0';
}

# Set SSH options for remote workers (before forking job-master)
$Smak::remote_cd = $remote_cd if $remote_cd;
if ($ssh_host) {
    # Parse --ssh syntax:
    #   --ssh host           (legacy: all workers on one host)
    #   --ssh host1:N,host2:N  (distributed: N workers per host, rest local)
    my @specs = split(/,/, $ssh_host);
    my @hosts;
    for my $spec (@specs) {
        if ($spec =~ /^([^:]+):(\d+)$/) {
            push @hosts, {host => $1, count => int($2), mount => undef};
        } else {
            # No count - legacy single-host mode (all workers on this host)
            push @hosts, {host => $spec, count => 0, mount => undef};
        }
    }
    # If any host has count=0 (no explicit count), use legacy single-host mode
    # unless --local-workers is specified, which implies distributed mode
    my $has_legacy = grep { $_->{count} == 0 } @hosts;
    if ($has_legacy && !defined($local_workers)) {
        # Legacy: single host gets all -j workers
        $Smak::ssh_host = $hosts[0]{host};
    } elsif ($has_legacy) {
        # Legacy host with --local-workers: treat as distributed
        # Assign remaining workers (total - local) to the remote host
        my $local_count = $local_workers;
        my $remote_count = ($jobs > $local_count) ? $jobs - $local_count : 1;
        $hosts[0]{count} = $remote_count;
        @Smak::ssh_hosts = @hosts;
    } else {
        # Multi-host: distribute workers
        my $remote_total = 0;
        $remote_total += $_->{count} for @hosts;
        # --local-workers controls how many local workers to add (default: 0 with --ssh)
        my $local_count = defined($local_workers) ? $local_workers : 0;
        my $total = $remote_total + $local_count;
        if (!$jobs_specified || $jobs < $total) {
            $jobs = $total;
            $jobs_specified = 1;
        }
        @Smak::ssh_hosts = @hosts;
    }
}

# Detect FUSE filesystem early (before makefile parsing and Makefile.smak execution)
# This allows Makefile.smak to make decisions based on FUSE status (e.g., auto-rescan)
my $fuse_detected = 0;
my ($fuse_server, $fuse_path) = Smak::get_fuse_remote_info('.');
if (defined $fuse_server) {
    $fuse_detected = 1;
    $ENV{SMAK_FUSE_DETECTED} = 1;
    $ENV{SMAK_FUSE_SERVER} = $fuse_server;
    $ENV{SMAK_FUSE_PATH} = $fuse_path;
    print "Detected FUSE filesystem: $fuse_server at $fuse_path\n" unless $silent;
}

# If scanner mode, run standalone file watcher (no Makefile needed)
if (defined $scanner_paths) {
    my @paths = split(/,/, $scanner_paths);
    Smak::run_standalone_scanner(@paths);
    exit 0;
}

# Parse the makefile FIRST (before forking job-master)
# This ensures %rules is populated when job-master inherits it
#
# For CMake build directories, read the CMake metadata directly instead
# of interpreting the generated Makefiles (which use cmake -E commands
# that cause quoting/substitution issues).
# A build directory configured by smak's CMake interpreter is configured
# again when a CMake input it read has changed
# Read as make reads them: a makefile named with -f that is not one of the
# project's (the top Makefile, CMakeFiles/Makefile2), and the makefiles of
# CMake's try_compile scratch projects (which have a CMakeCache.txt too;
# cmake runs `$(MAKE) -f Makefile cmTC_*/fast` there, and that Makefile
# runs `$(MAKE) -f CMakeFiles/cmTC_*.dir/build.make ...`).
my $cmake_try_compile = do { require Cwd; (Cwd::getcwd() // '') =~ m{/CMakeFiles/(?:CMakeScratch/TryCompile-[^/]+|CMakeTmp)$} };
my $cmake_project_makefile = !$cmake_try_compile && (!$makefile_given
    || $makefile =~ m{^(?:\./)?(?:Makefile|makefile|GNUmakefile|CMakeFiles/Makefile2)$});
SmakCMakeInterp::reconfigure_if_stale('.') if $cmake_project_makefile;
if ($cmake_project_makefile && SmakCMake::is_cmake_build_dir('.')) {
    print "SmakCMake: detected CMake build directory\n" unless $silent;
    $Smak::makefile = $makefile;
    SmakCMake::try_cmake_project('.', \%Smak::fixed_deps, \%Smak::fixed_rule,
        \%Smak::MV, $makefile);
    $Smak::default_target //= 'all';
} else {
    # $(error) and syntax errors stop make with status 2
    eval { parse_makefile($makefile); 1 } or do {
        print STDERR $@;
        exit 2;
    };
    Smak::finish_makeflags();
    Smak::remake_missing_includes($makefile);
}

# Auto-load <makefile>.smak if it exists
my $auto_script = "$makefile.smak";
if (-f $auto_script) {
    print "Auto-loading script: $auto_script\n" if $ENV{SMAK_DEBUG};
    execute_script_file($auto_script);
}

# When SMAK_JOB_SERVER is set, we're a child of another smak with a job server.
# Connect back to the parent job-server and relay our targets as jobs.
if ($ENV{SMAK_JOB_SERVER}) {
    my $rc = Smak::relay_to_job_server(@targets);
    exit($rc) if defined $rc;
    delete $ENV{SMAK_JOB_SERVER};
    if (@Smak::dir_msgs) {   # not relayed: this smak builds by itself
        print "$Smak::dir_msgs[0]\n";
        ($entered_dir) = $Smak::dir_msgs[0] =~ /'(.*)'$/;
        @Smak::dir_msgs = ();
    }
}

SEQUENTIAL_BUILD:

# -check mode: validate smak -n output matches make -n
# Only does dry-runs (smak -n vs make -n), never builds
# --check: print report, exit with result code
# --check=quiet: silent, exit with result code
if ($check) {
    my $check_target = @targets ? $targets[0] : Smak::get_default_target();
    unless (defined $check_target) {
        die "$Smak::MKP: *** No target specified for -check and no default target found. Stop.\n";
    }
    my ($match, $report) = Smak::run_check_mode($check_target, $makefile);
    # Only print output if not quiet mode
    print $report unless $check eq 'quiet';
    # Exit codes: 0 = match, 1 = mismatch, 2 = error
    my $check_exit_code = ($match == 1 ? 0 : ($match == 0 ? 1 : 2));
    exit($check_exit_code);
}

# -test mode: full regression test
# -test=<target1>,<target2>  (e.g., -test=clean,all)
# Steps: check, then sequential build, then -j1, then -j3
if ($test) {
    my ($target1, $target2) = split(/,/, $test, 2);
    unless (defined $target1 && defined $target2 && $target1 ne '' && $target2 ne '') {
        die "$Smak::MKP: *** -test requires two comma-separated targets (e.g., -test=clean,all). Stop.\n";
    }
    my $exit = Smak::run_test_mode($target1, $target2, $makefile);
    exit($exit);
}

# Start job server if parallel builds are requested
# Skip in debug or CLI mode (CLI mode starts its own server in run_cli)
# Dry-run mode DOES use the job server (with dummy worker)
unless ($debug || $cli) {
    start_job_server();
}

# Handle Makefile remaking (like GNU make)
# Check if the makefile itself has a rule and needs to be remade
# Skip in dry-run mode to avoid executing remake commands
unless ($debug || $dry_run) {
    my $makefile_has_rule = 0;
    my $key = "$makefile\t$makefile";

    # Check if makefile is a target
    if (exists $Smak::fixed_deps{$key} || exists $Smak::pattern_deps{$key} || exists $Smak::pseudo_deps{$key}) {
        $makefile_has_rule = 1;
    }

    if ($makefile_has_rule && -f $makefile) {
        # Only rebuild if Makefile is out of date (like GNU make)
        if (Smak::needs_rebuild($makefile)) {
            # Get current modification time
            my $old_mtime = (stat($makefile))[9];

            # Try to build the makefile
            eval {
                build_target($makefile);
            };

            # Check if makefile was modified
            if (-f $makefile) {
                my $new_mtime = (stat($makefile))[9];
                if ($new_mtime > $old_mtime) {
                    # Makefile was remade, re-parse it
                    parse_makefile($makefile);
                }
            }
        }
    }
}

# Execute script file if specified
if ($script_file) {
    execute_script_file($script_file);
}

# If CLI mode, enter interactive loop
if ($cli) {
    # SSH options already set above (before makefile parsing)
    # @Smak::ssh_hosts and $Smak::remote_cd are already configured

    print "Smak CLI mode - type 'help' for commands\n";
    print "Makefile: $makefile\n";
    print "Parallel jobs: $jobs\n";

    # Start job server if parallel builds are configured
    my $own_server = 0;
    if ($jobs > 1) {
        print "Starting job server...";
        start_job_server();
        print " ($Smak::job_server_pid)\n" if $Smak::job_server_pid;
        $own_server = 1;
    }
    print "\n";

    $SmakCli::cli_owner = $$;
    
    # Enter unified CLI
    my $quiet=0;
    my $result;
    while (1) {
	$result = Smak::unified_cli(
	    socket => $Smak::job_server_socket,
	    server_pid => $Smak::job_server_pid,
	    mode => 'standalone',
	    jobs => $jobs,
	    makefile => $makefile,
	    own_server => $own_server,
	    quiet => $quiet++,
	    );
	
	if (! defined $result) { # hard interrupt, reset IO and server
	    close STDIN;
	    open  STDIN,"</dev/tty";
	    if ($own_server) {
		stop_job_server();
		if ($jobs > 1) {
		    print "\rRestarting job server...";
		    start_job_server();
		    print " ($Smak::job_server_pid)\n" if $Smak::job_server_pid;
		}
	    }
	    next;
	}
	last;
    }

    $SmakCli::cli_owner = -1;
    
    # Stop job server if we own it
    if ($own_server && "stop" eq $result) {
        stop_job_server();
    }
    exit 0;
}

# If not in debug mode, build targets
# A goal, with make's message when building it started no command:
# "'X' is up to date." for a target with a recipe, "Nothing to be done for
# 'X'." for one without (or a phony one). -s silences both.
my $kg_goal_failed = 0;
sub build_goal {
    my ($goal) = @_;
    my $before = $Smak::commands_started;
    if ($Smak::keep_going && !$Smak::job_server_socket) {
        # -k: the other goals are still made
        unless (Smak::keep_going_build($goal)) { $kg_goal_failed = 1; return; }
    } else {
        build_target($goal);
    }
    return if $silent || $Smak::silent_mode || $dry_run;
    return if $Smak::commands_started != $before;
    my $msg = ($Smak::target_has_cmds{$goal} && !Smak::is_declared_phony($goal))
        ? "$Smak::MKP: '$goal' is up to date.\n" : "$Smak::MKP: Nothing to be done for '$goal'.\n";
    print $msg;
}

if (!$debug) {
    my $build_failed = 0;
    my $build_error = '';

    # Wrap build in eval to catch failures but still allow report prompt
    eval {
        # If no targets specified, build default target (like gmake)
        if (!@targets) {
            my $default_target = get_default_target();
            if (defined $default_target) {
                build_goal($default_target);
            } else {
                die "$Smak::MKP: *** No targets.  Stop.\n";
            }
        } else {
            # Build specified targets.  Refuse up front what make would refuse:
            # a goal with no rule of any kind and no file behind it.
            foreach my $target (@targets) {
                die "$Smak::MKP: *** No rule to make target '$target'.  Stop.\n"
                    unless Smak::goal_has_rule($target);
            }
            foreach my $target (@targets) {
                build_goal($target);
            }
        }
        die $Smak::NOT_REMADE if $kg_goal_failed;   # messages printed already
    };

    # make deletes the intermediate files it made (sequential build; the
    # job-master does it for -j)
    Smak::remove_made_intermediates();

    # Wait for all submitted jobs to complete before shutting down
    # Only wait if there are jobs pending - if all commands were handled as built-ins,
    # no jobs were submitted and we can skip straight to shutdown
    my $job_server_exit_code = 0;
    if ($Smak::job_server_socket && keys %Smak::in_progress) {
        # Record when we start waiting - ignore IDLE messages from before this time
        my $wait_start_time = time();

        # Keep reading until we get IDLE (all work complete) or connection closes
        while (1) {
            # Read job completion notifications from job server
            my $response = <$Smak::job_server_socket>;
            unless (defined $response) {
                # The job server went away before it said the build was over
                # (it died, e.g. on its deadlock assertion): the build failed.
                STDOUT->flush();
                print STDERR "$Smak::MKP: *** job server exited before the build finished.  Stop.\n";
                $job_server_exit_code = 2 if $job_server_exit_code < 2;
                last;
            }

            chomp $response;
            if ($response =~ /^JOB_COMPLETE (.+?) (\d+)$/) {
                my ($target, $exit_code) = ($1, $2);
                delete $Smak::in_progress{$target};
                if ($exit_code != 0) {
                    warn "Job failed: $target (exit $exit_code)\n" if $verbose;
                    $job_server_exit_code = $exit_code if $exit_code > $job_server_exit_code;
                }
            }
            # IDLE means all work is complete - includes final exit code and timestamp
            elsif ($response =~ /^IDLE\s+(\d+)\s+([\d.]+)$/) {
                my ($idle_exit, $idle_time) = ($1, $2);
                # Ignore IDLE messages from before we started waiting
                next if $idle_time < $wait_start_time;
                $job_server_exit_code = $idle_exit if $idle_exit > $job_server_exit_code;
                last;
            }
            # A goal not made because a prerequisite failed (-k)
            elsif ($response =~ /^NOT_REMADE (.+)$/) {
                my $t = $1;
                if ($Smak::keep_going && !$dry_run
                    && grep { $_ eq $t } (@targets ? @targets : (get_default_target() // ()))) {
                    STDOUT->flush();
                    print STDERR "$Smak::MKP: Target '$t' not remade because of errors.\n";
                }
            }
            # Also handle other messages to prevent blocking
            elsif ($response =~ /^OUTPUT (.*)$/) {
                print "$1\n";   # recipe output: -s only silences command echo
                STDOUT->flush();
            }
            elsif ($response =~ /^ERROR (.*)$/) {
                warn "ERROR: $1\n";
            }
        }
    }

    # Stop job server - batch mode always shuts down cleanly
    stop_job_server();

    my $sts = wait_for_jobs();

    # Check if build failed
    if ($@) {
        $build_failed = 1;
        $build_error = $@;
    }

    # If in report mode, run dry-run comparison between smak and make
    if ($report) {
        tee_print("\n" . "=" x 50 . "\n");
        tee_print("Running dry-run comparison (smak -n vs make)...\n");
        tee_print("=" x 50 . "\n");

        # Build target list for commands
        my $target_args = @targets ? join(' ', @targets) : '';

        # Run smak -n
        my $smak_dryrun_file = "$report_dir/smak-dryrun.txt";
        my $smak_cmd = "$ENV{SMAK_LAUNCHER} -n -f '$makefile' $target_args 2>&1";
        my $smak_result = `$smak_cmd`;
        open(my $smak_fh, '>', $smak_dryrun_file) or warn "Cannot write to $smak_dryrun_file: $!\n";
        if ($smak_fh) {
            print $smak_fh $smak_result;
            close($smak_fh);
        }

        # Prompt for make comparison type
        my $make_type = 'full';  # Default to full build log
        if (!$yes) {
            print "\nSelect make comparison type:\n";
            print "  1) make -n only (fast dry-run)\n";
            print "  2) make clean ; make -n ; make --trace (complete build log)\n";
            print "Choice [2]: ";
            my $choice = <STDIN>;
            chomp $choice if defined $choice;
            $make_type = 'simple' if $choice eq '1';
        }

        # Run make comparison based on user choice
        my $make_dryrun_file = "$report_dir/make-dryrun.txt";
        if ($make_type eq 'full') {
            tee_print("Running full build: make clean ; make -n ; make --trace\n");

            # Run make clean
            tee_print("Running make clean...\n");
            my $clean_result = `make clean -f '$makefile' 2>&1`;
            my $clean_file = "$report_dir/make-clean.txt";
            open(my $clean_fh, '>', $clean_file) or warn "Cannot write to $clean_file: $!\n";
            if ($clean_fh) {
                print $clean_fh $clean_result;
                close($clean_fh);
            }

            # Run make -n
            tee_print("Running make -n...\n");
            my $make_cmd = "make -n -f '$makefile' $target_args 2>&1";
            my $make_result = `$make_cmd`;
            open(my $make_fh, '>', $make_dryrun_file) or warn "Cannot write to $make_dryrun_file: $!\n";
            if ($make_fh) {
                print $make_fh $make_result;
                close($make_fh);
            }

            # Run make --trace
            tee_print("Running make --trace (this will actually build)...\n");
            my $trace_file = "$report_dir/make-trace.txt";
            my $trace_cmd = "make --trace -f '$makefile' $target_args 2>&1";
            my $trace_result = `$trace_cmd`;
            open(my $trace_fh, '>', $trace_file) or warn "Cannot write to $trace_file: $!\n";
            if ($trace_fh) {
                print $trace_fh $trace_result;
                close($trace_fh);
            }

            tee_print("Full build outputs saved:\n");
            tee_print("  make clean: $clean_file\n");
            tee_print("  make -n: $make_dryrun_file\n");
            tee_print("  make --trace: $trace_file\n");
        } else {
            # Simple dry-run only
            my $make_cmd = "make -n -f '$makefile' $target_args 2>&1";
            my $make_result = `$make_cmd`;
            open(my $make_fh, '>', $make_dryrun_file) or warn "Cannot write to $make_dryrun_file: $!\n";
            if ($make_fh) {
                print $make_fh $make_result;
                close($make_fh);
            }
        }

        tee_print("Dry-run outputs saved:\n");
        tee_print("  smak -n: $smak_dryrun_file\n");
        tee_print("  make -n: $make_dryrun_file\n");

        tee_print("\n=== BUILD REPORT COMPLETE ===\n");
        tee_print("Log saved to: $report_dir/build.log\n");
        tee_print("Dry-run comparison: smak-dryrun.txt vs make-dryrun.txt\n");
        close($log_fh) if $log_fh;

        # Ask user if they want to commit the bug report (even if build failed)
        prompt_commit_bug_report($report_dir, $yes);

        # If build failed, exit with error after prompt
        if ($build_failed || $job_server_exit_code) {
            exit($job_server_exit_code || 1);
        }
    } else {
        # Not in report mode - re-throw the build error if it failed
        if ($build_failed) {
            print STDERR $build_error unless $build_error eq $Smak::NOT_REMADE;
            exit 2;   # GNU make's status for a failed build
        }
    }

    # GNU make exits 2 when a recipe failed, whatever the command's status
    exit($job_server_exit_code ? 2 : 0);
}

sub prompt_commit_bug_report {
    my ($report_dir, $auto_yes) = @_;

    my $should_commit = 0;

    # If -yes flag is set, automatically commit
    if ($auto_yes) {
        print "\nAuto-committing bug report (--yes flag set)...\n";
        $should_commit = 1;
    } else {
        # Check if running interactively (has a terminal)
        if (!-t STDIN) {
            print "\nNote: Not running interactively, skipping commit prompt.\n";
            return;
        }

        print "\n";
        print "=" x 50 . "\n";
        print "Commit bug report to repository?\n";
        print "=" x 50 . "\n";
        print "Report directory: $report_dir\n\n";
        print "Do you want to commit this bug report to the git repository? (y/N): ";

        my $response = <STDIN>;
        chomp($response) if defined $response;

        $should_commit = ($response && $response =~ /^[Yy]/);
    }

    return unless $should_commit;

    # Save current directory
    use Cwd;
    my $original_dir = getcwd();

    # Change to smak directory (where bugs/ is located)
    chdir($RealBin) or do {
        warn "Warning: Cannot change to smak directory $RealBin: $!\n";
        return;
    };

    # Check if we're in a git repository
    my $in_git_repo = system("git rev-parse --git-dir >/dev/null 2>&1") == 0;

    if (!$in_git_repo) {
        print "\nNote: Not in a git repository, skipping commit prompt.\n";
        chdir($original_dir);
        return;
    }

    # Commit the bug report
    print "\nCommitting bug report...\n";

    # Get current branch name
    my $branch = `git branch --show-current`;
    chomp($branch);

    # Extract directory name (project-timestamp) from report directory
    my $dir_name = (split(/\//, $report_dir))[-1];

    # Get relative path for git (bugs/project-timestamp)
    my $git_path = "bugs/$dir_name";

    # Debug: show current directory and path being added
    my $cwd = getcwd();
    print "Current directory: $cwd\n" if $auto_yes;
    print "Adding path: $git_path\n" if $auto_yes;
    print "Path exists: " . (-d $git_path ? "yes" : "no") . "\n" if $auto_yes;

    # Add the bug report directory (force add since bugs/ is in .gitignore)
    my $add_result = system("git add -f $git_path");
    if ($add_result != 0) {
        if ($auto_yes) {
            warn "Warning: Failed to add bug report to git. Continuing anyway (--yes flag set)...\n";
        } else {
            warn "Warning: Failed to add bug report to git. Continue anyway? (y/N): ";
            my $cont = <STDIN>;
            chomp($cont) if defined $cont;
            chdir($original_dir);
            return unless $cont && $cont =~ /^[Yy]/;
        }
    }

    # Create commit message
    my $commit_msg = "Add bug report $dir_name\n\n" .
                    "Generated by smak -Kreport\n" .
                    "Makefile: $makefile\n" .
                    "Report directory: $report_dir\n";

    # Commit
    my $commit_result = system("git", "commit", "-m", $commit_msg);
    if ($commit_result != 0) {
        warn "Warning: Failed to commit bug report.\n";
        chdir($original_dir);
        return;
    }

    print "Bug report committed successfully.\n";

    # Push to remote (auto-push if auto_yes, otherwise prompt)
    if ($auto_yes) {
        print "\nAuto-pushing to remote (--yes flag set)...\n";
        my $push_result = system("git push origin $branch");
        if ($push_result == 0) {
            print "Bug report pushed successfully.\n";
        } else {
            warn "Warning: Failed to push to remote. Continuing anyway (--yes flag set)...\n";
        }
    } else {
        print "\nPush to remote repository? (y/N): ";
        my $push_response = <STDIN>;
        chomp($push_response) if defined $push_response;

        if ($push_response && $push_response =~ /^[Yy]/) {
            print "\nPushing to remote...\n";
            my $push_result = system("git push origin $branch");
            if ($push_result == 0) {
                print "Bug report pushed successfully.\n";
            } else {
                warn "Warning: Failed to push to remote.\n";
            }
        } else {
            print "Skipping push. You can push later with: git push origin $branch\n";
        }
    }

    # Return to original directory
    chdir($original_dir);
}

# Job server relay check moved earlier in the file (before start_job_server)

# Debug mode - enter interactive debugger
# Job server is optional - auto-rescan works without it via select() timeout
# If -j flag is specified, start job server for parallel builds
if ($jobs > 0 && !$Smak::job_server_socket) {
    start_job_server();
}

interactive_debug();

# Clean up job server if it was started
if ($Smak::job_server_socket) {
    stop_job_server();
}
