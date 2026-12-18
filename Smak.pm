package Smak;

use strict;
use warnings;
use Exporter qw(import);
use POSIX ":sys_wait_h";
use Term::ReadLine;
use SmakCli;
use Time::HiRes qw(time);
use File::Path qw(make_path remove_tree);
use File::Copy qw(copy move);

use Carp 'verbose'; # for debug trace
	            # print STDERR Carp::confess( @_ ) if $ENV{SMAK_DEBUG};

our $VERSION = '1.0';
# The GNU make whose behaviour smak follows: `smak --version` and
# $(MAKE_VERSION) report it, so scripts that check for GNU make (Verilator's
# test driver, configure scripts) accept smak.
our $GNU_MAKE_VERSION = '4.4.1';
our $FEATURES = 'target-specific order-only else-if shortest-stem notintermediate';

# $(MAKE_HOST): the build triplet GNU make was configured for
sub make_host {
    require POSIX;
    my ($sys, undef, undef, undef, $mach) = POSIX::uname();
    return $sys eq 'Linux' ? "$mach-pc-linux-gnu" : "$mach-" . lc($sys);
}

# Set process name visible in ps and /proc/*/comm
# Uses prctl(PR_SET_NAME) on Linux
sub set_process_name {
    my ($name) = @_;
    $0 = $name;  # Set command line (visible in ps aux)

    # PR_SET_NAME = 15, set process name (max 16 chars including null)
    my $PR_SET_NAME = 15;
    $name = substr($name, 0, 15);  # Truncate to 15 chars
    syscall(157, $PR_SET_NAME, $name);  # 157 = SYS_prctl on x86_64
}

# Assertion support - can be disabled for production builds
# To disable assertions, change this constant to 0
use constant ASSERTIONS_ENABLED => 1;

# Assert a condition or die with a message
# These assertions are designed to catch internal logic errors and can be
# stripped out by setting ASSERTIONS_ENABLED to 0 for production builds
sub assert_or_die {
    return unless ASSERTIONS_ENABLED;
    my ($condition, $message) = @_;
    unless ($condition) {
        die "ASSERTION FAILED: $message\n";
    }
}

# Helper function to print verbose messages (smak-specific, not GNU make compatible)
# If SMAK_VERBOSE='w', shows a spinning wheel instead of printing
my @wheel_chars = qw(/ - \\);
my $wheel_pos = 0;

sub vprint {
    my $mode;

    return if (! defined ($mode = $ENV{SMAK_VERBOSE}));

    if ($mode eq 'w') {
        # Spinning wheel mode - update in place
        # Only show wheel if STDERR is a real terminal
        return unless -t STDERR;
        # Clear line, show wheel, flush
        print STDERR "\r" . $wheel_chars[$wheel_pos] . "  \r";
        STDERR->flush();
        $wheel_pos = ($wheel_pos + 1) % scalar(@wheel_chars);
    } elsif (1 == $mode) {
        # Normal verbose mode
        print STDERR @_;
    }
}

sub dprint { # for debugging v->d
    print STDERR @_;
}

our @EXPORT_OK = qw(
    parse_makefile
    build_target
    interactive_debug
    execute_script
    get_default_target
    get_rules
    set_report_mode
    set_dry_run_mode
    set_silent_mode
    set_jobs
    set_max_retries
    set_keep_going
    set_fail_fast
    start_job_server
    stop_job_server
    tee_print
    expand_vars
    add_rule
    cmd_rm
    cmd_touch
    cmd_ignore
    modify_rule
    modify_deps
    delete_rule
    save_modifications
    list_targets
    list_variables
    get_variable
    get_fuse_remote_info
    show_dependencies
    wait_for_jobs
    vprint
    cmd_needs
    cmd_touch
    cmd_rm
    cmd_ignore
    cmd_dirty
    run_check_mode
);

our %EXPORT_TAGS = (
    all => \@EXPORT_OK,
);

# Names of make functions we've already warned as unsupported
our %SmakUnknownFunc;

# Separate hashes for different rule types
our %fixed_rule;
# "FILE:LINE" of each recipe line, for make's "[FILE:LINE: target] Error N"
# and $(error) in a recipe: by fixed-rule key, and by recipe text for the
# rest (pattern, suffix rules; the first rule with that text wins).
our %rule_locs;
our %recipe_locs_by_text;
our %fixed_deps;
our %mentioned_files;      # names mentioned in the makefile (is_mentioned)
our $mentioned_built = 0;
our @intermediates_made;   # [path, name] intermediate files made (seq mode)
our $include_key_makefile;  # rule-key makefile while included files are read (parse_included_makefile)
our %fixed_order_only;  # Order-only prerequisites (after |) - don't affect rebuild timestamp checking
our %pattern_rule;
our %pattern_deps;
our %pattern_order_only;  # Order-only prerequisites for pattern rules
our %pattern_meta;        # per variant, aligned with %pattern_deps: "SEQ TERMINAL" (definition order; 1 for `%:: x`)
our $pattern_seq = 0;
our %grouped_siblings;   # "mf\ttarget" => [targets of its `a b &: ...` rule]
our %grouped_done;       # made by a group's recipe this run
our $second_expansion = 0;
our @se_key_order;          # targets with second-expansion text, in definition order   # .SECONDEXPANSION: seen (rules after it)
our @extra_makefiles;   # -f makefiles after the first: read after it
our %pattern_cancelled;   # "key\tprereqs" => 1: `%.o: %.c` with no recipe (built-ins too)
our $rule_terminal = 0;   # the rule line being read is a double-colon one
our %pseudo_rule;
our %pseudo_deps;
our %pseudo_order_only;  # Order-only prerequisites for pseudo rules

# Suffix rules
our @suffixes;  # List of suffixes from .SUFFIXES directive
our %suffix_rule;  # Suffix rules keyed by "$makefile\t$source_suffix\t$target_suffix"
our %suffix_deps;  # Suffix dependencies (usually empty)

# Track multi-output pattern rules (e.g., parse%cc parse%h: parse%y)
# Maps a canonical rule key to array of all target patterns in the group
# Key format: "makefile\tprereqs\tcommand"
# Value: ["target1", "target2", ...]
our %multi_output_groups;

# Reverse mapping: target pattern -> all patterns in its group
# Key format: "makefile\ttarget_pattern"
# Value: ["target1", "target2", ...] (all targets including this one)
our %multi_output_siblings;

# Runtime mapping: individual target -> compound target that builds it
# Populated when compound targets are queued, consulted when queueing dependencies
# Key: full target path (e.g., "vhdlpp/parse.h")
# Value: compound target name (e.g., "vhdlpp/parse.cc&vhdlpp/parse.h")
our %target_to_compound;

# Post-build hooks: target -> command string to run after successful build
# For compound targets, defaults to "check-siblings <sibling1> <sibling2> ..."
our %post_build;

# VPATH search directories: pattern => [directories]
our %vpath;

# Inactive implicit rule patterns - dynamically detected
# Maps pattern names to boolean (1 = inactive, skip processing)
our %inactive_patterns;

# Source control file extensions/suffixes to always ignore
# These should never be built as targets (prevents infinite recursion)
our %source_control_extensions = (
    ',v' => 1,      # RCS files (foo,v)
);

# Source control directory patterns that indicate recursion
# Check for repeated directories like RCS/RCS/ or SCCS/SCCS/
sub has_source_control_recursion {
    my ($path) = @_;

    # Check for repeated RCS/ directories
    return 1 if $path =~ m{RCS/.*RCS/};

    # Check for repeated SCCS/ directories
    return 1 if $path =~ m{SCCS/.*SCCS/};

    # Check for repeated s. prefix (SCCS recursion: s.s.foo)
    return 1 if $path =~ m{/s\..*[/.]s\.};
    return 1 if $path =~ m{^s\..*[/.]s\.};

    return 0;
}

# Check if a dependency should be filtered out (source control file)
# Returns 1 if dependency should be filtered, 0 otherwise
sub should_filter_dependency {
    my ($dep) = @_;

    # Filter source control pattern dependencies to prevent recursion
    # Only filter source control directories (RCS, SCCS, CVS) - not general build directories
    # The problem: rules like "%: RCS/%,v" create infinite loops
    # Solution: Filter these patterns when the source control directory doesn't exist
    if ($dep =~ /%/ && $dep =~ m{/}) {
        # Extract the directory part before the % wildcard
        if ($dep =~ m{^([^%/]+)/}) {
            my $dir_part = $1;
            # Only filter KNOWN source control directories when they don't exist
            # This prevents recursion (RCS/RCS/, SCCS/SCCS/) when the base dir doesn't exist
            # But allows normal build directories to work even if they don't exist yet
            if ($dir_part =~ /^(RCS|SCCS|CVS)$/ && !-d $dir_part) {
                warn "DEBUG: Filtering source control pattern dependency '$dep' - directory '$dir_part' does not exist\n" if $ENV{SMAK_DEBUG};
                return 1;
            }
        }
    }

    # Filter SCCS-style prefix patterns (s.%) when no matching files exist
    # This prevents infinite recursion from rules like "%: s.%" when no s.* files exist
    if ($dep =~ /^s\.%/) {
        my @matching_files = glob("s.*");
        if (@matching_files == 0) {
            warn "DEBUG: Filtering SCCS pattern dependency '$dep' - no s.* files exist\n" if $ENV{SMAK_DEBUG};
            return 1;
        }
    }

    # Check for source control file extensions (,v) in non-pattern deps
    for my $ext (keys %source_control_extensions) {
        return 1 if $dep =~ /\Q$ext\E/;
    }

    # Check for source control directory recursion (RCS/RCS/, SCCS/SCCS/)
    return 1 if has_source_control_recursion($dep);

    # Check for inactive patterns (legacy fallback for edge cases)
    return 1 if is_inactive_pattern($dep);

    return 0;
}

our @job_queue;

# Layered job scheduling - jobs organized by dependency depth
# Layer 0 = leaves (no buildable deps), higher layers depend on lower layers
# Dispatch from layer 0 upward; when layer N completes, layer N+1 can run
our @job_layers;         # Array of arrays: $job_layers[layer] = [job1, job2, ...]
our %target_layer;       # target => layer number
our $current_dispatch_layer = 0;  # Layer currently being dispatched from
our $max_dispatch_layer = 0;      # Highest layer number

# Hash for Makefile variables
our %MV;

# Command-line variable overrides (VAR=VALUE from command line)
our %cmd_vars;
our @cmd_var_order;          # their order, for MAKEOVERRIDES
our %cmd_var_simple;         # defined with :=
our $makeoverrides_set = 0;   # the makefile assigned MAKEOVERRIDES

# Goals given on the command line: $(MAKECMDGOALS) of the makefile read next
our @cmd_goals;
our $goals_mentioned = 0;   # the makefile text names MAKECMDGOALS

# Environment variables are make variables, as in GNU make: read into %MV
# when a makefile is parsed (import_environment).
our %env_vars;        # name => value, as imported by the current parse
# `export VAR` (1) and `unexport VAR` (0) of the current makefile
our %exported_vars;
# What apply_exports changed in %ENV: [pid, {name => previous value}]
our @exports_undo;

# Track phony targets (from ninja builds)
our %phony_targets;

# Track modifications for saving
our @modifications;

# Cache of targets that need rebuilding (populated during initial pass/dry-run)
our %stale_targets_cache;

# Files to ignore for dependency checking
our %ignored_files;

# Target-specific variable assignments (e.g., "target: VAR += value")
# Key: "$makefile\t$target" (expanded target name)
# Value: arrayref of { var => 'VAR', op => '+=', value => 'transformed_value' }
our %target_specific_vars;
# For make's "Nothing to be done for 'X'." / "'X' is up to date.": recipe
# command lines started so far, and whether build_target found a recipe
# (even an empty one, `all: ;`) for a target.
our $commands_started = 0;
# Where make text comes from, for make's "FILE:LINE: ..." messages: the
# makefile being read and the first line of the logical line being handled
# ($reader_line counts the physical lines read so far), or, while a recipe
# is expanded or run, the recipe line's place ($recipe_loc, "FILE:LINE").
our ($parse_file, $parse_line, $reader_line, $recipe_loc);
our %target_has_cmds;
our %static_stem;   # "$makefile\t$target" => stem of its static pattern rule ($*)

# Automatic variable context for recipe expansion.
# Set via local() before calling expand_vars so that functions like
# $(notdir $@) see the actual target path during variable expansion.
# Keys: '@' ($@), '<' ($<), '^' ($^), '+' ($+), '|' ($|), '?' ($?), '*' ($*)
our %auto_vars;

# Directories to ignore for dependency checking (from SMAK_IGNORE_DIRS env var)
# These are system directories we know won't change during builds
our @ignore_dirs;
our %ignore_dir_mtimes;  # Cache of directory mtimes for ignored dirs

# State caching variables
our $cache_dir;  # Directory for cached state (from SMAK_CACHE_DIR or default)
our %parsed_file_mtimes;  # Track [mtime, size] of all parsed makefiles for cache validation
# Set when parsing ran $(info)/$(warning)/$(error): make prints those on
# every run, so such a makefile is not cached (loading skips the parse).
our $parse_side_effects = 0;
our $CACHE_VERSION = 23;  # Increment to invalidate old caches (bumped: recipe line locations)

# Control variables
our $timeout = 5;  # Timeout for print command evaluation in seconds
our $prompt = "smak> ";  # Prompt string for interactive mode
our $echo = 0;  # Echo command lines (including prompt)

# Internal state
our $makefile;
our $default_target;
our $report_mode = 0;
our $log_fh;
our $dry_run_mode = 0;
our $silent_mode = 0;
# make's recursion level ($(MAKELEVEL)) and the name its messages start
# with: "smak", "smak[1]" in a sub-make.
our $makelevel = 0;
our $MKP = 'smak';
# A sub-make relaying to a job-master sends its "Entering directory" and
# "Leaving directory" lines there, in order with its jobs' output.
our @dir_msgs;
our $capture_targets;  # When set to a hashref, build_target records {deps, rule, exec_dir} per target
our $relay_capture_mode = 0;  # When set, build_target skips fork-expand of recursive makes (child relay mode)
our $no_builtins = 0;  # When set, dispatch loop bypasses builtin processing (for testing)

# Rebuild behavior
# When true (default), rebuild missing intermediate files even if final target is up-to-date (matches make)
# When false, skip rebuilding missing intermediates if final target is up-to-date and sources unchanged
# Can be controlled via SMAK_REBUILD_INTERMEDIATES environment variable (0/1)
our $rebuild_missing_intermediates = $ENV{SMAK_REBUILD_INTERMEDIATES} // 1;  # Default: true (match make behavior)

# Job server state
our $jobs = 1;  # Number of parallel jobs
our $max_retries = 1;  # Maximum retry count for failed jobs
our $ssh_host = '';  # SSH host for remote workers (legacy single-host)
our @ssh_hosts;      # [{host=>'vm1', count=>4, mount=>undef}, ...] for multi-host
our $remote_cd = '';  # Remote directory for SSH workers
our $job_server_socket;  # Socket to job-master
our $in_job_server = 0;  # Set to 1 inside run_job_master
our $job_server_pid;  # PID of job-master process
our $job_server_master_port;  # Master port for reconnection
our $project_root;  # Root directory of project (set by job-master at startup)
our $job_server_idle_timeout = 600;  # Idle timeout in seconds (0 = no timeout, default 10 min)
our $detached_server_pid;  # PID of detached job-master (skip in wait_for_jobs)
our $keep_going = 0;  # If true, continue building other targets after a failure (like make -k)
our $fail_fast = 0;   # If >0, abort the run once this many jobs have failed
our $failed_job_count = 0;  # Running tally of failed jobs (for fail-fast + reporting)

# Output control
our $stomp_prompt = "\r        \r";  # Clear spinner area (8 chars) before printing

sub set_report_mode {
    my ($enabled, $fh) = @_;
    $report_mode = $enabled;
    $log_fh = $fh if $fh;
}

sub set_dry_run_mode {
    my ($enabled) = @_;
    $dry_run_mode = $enabled;
}

sub set_silent_mode {
    my ($enabled) = @_;
    $silent_mode = $enabled;
}

sub set_jobs {
    my ($num_jobs) = @_;
    $jobs = $num_jobs;
}

sub set_max_retries {
    my ($num_retries) = @_;
    $max_retries = $num_retries;
}

sub set_keep_going {
    my ($enabled) = @_;
    $keep_going = $enabled;
}

# Abort the run once N jobs have failed (0 disables). This is a BOUNDED
# keep-going: dispatch continues through the first N-1 failures (so a regression
# sweep still gathers results) and tears down on the Nth, instead of running the
# whole job set only to report a pile of failures at the end.
sub set_fail_fast {
    my ($n) = @_;
    $fail_fast = $n // 0;
}

# Record a single job failure and decide whether dispatch should stop NOW.
# Call exactly once per failed job. With fail-fast active it overrides
# keep-going: keep going below the threshold, stop at or past it. Without it,
# the legacy rule -- stop on the first failure unless keep-going -- applies.
# A recipe command is run as `{ command; } 2>&1; echo EXIT_STATUS=$?` and its
# status read from that last line.  When the line does not come, the shell
# ended before reaching the echo: the recipe called `exit` (the braces are
# not a subshell), or the shell could not parse the command, or it was
# killed.  In each case the shell's own status ($? after close) is the
# command's: 0 after `exit 0`, which is success, as it is for make.
sub marker_missing_status {
    my ($status) = @_;
    return 128 + ($status & 127) if $status & 127;
    return $status >> 8;
}

sub note_job_failure {
    $failed_job_count++;
    if ($fail_fast) {
        if ($failed_job_count >= $fail_fast) {
            print STDERR "$MKP: fail-fast: aborting after $failed_job_count "
                . "job failure(s) (threshold $fail_fast)\n";
            return 1;
        }
        return 0;   # below threshold: bounded keep-going, press on
    }
    return !$keep_going;
}

# The "token ..." line of a job-master port file ('' if none).
# Remove this job-master's port file, and .smak.connect if it still points
# at it (a newer job-master may own the link by now).
sub remove_connect_files {
    my $port_file = get_port_file_dir() . "/smak-jobserver-$$.port";
    my $link = readlink('.smak.connect');
    unlink('.smak.connect') if defined $link && $link eq $port_file;
    unlink($port_file) if -f $port_file;
}

sub port_file_token {
    my ($file) = @_;
    open(my $fh, '<', $file) or return '';
    while (<$fh>) { return $1 if /^token (\S+)/ }
    return '';
}

sub start_job_server {
    my ($wait) = @_;
    $wait //= 0;  # Default to not waiting for workers

    use IO::Socket::INET;
    use IO::Select;
    use FindBin qw($RealBin);

    return if $jobs < 1;  # Need at least 1 worker for job server

    $SmakCli::cli_owner = $$; # parent not server or workers

    # `set reconnect = 1` (.smak.rc): reuse the detached job server recorded in
    # .smak.connect instead of starting another one.
    our $reconnect_port;
    our $job_server_reused = 0;
    if ($reconnect_port && !$job_server_socket) {
        $job_server_socket = IO::Socket::INET->new(
            PeerHost => '127.0.0.1', PeerPort => $reconnect_port,
            Proto => 'tcp', Timeout => 5);
        if ($job_server_socket) {
            $job_server_reused = 1;
            $job_server_master_port = $reconnect_port;
            my $link = readlink('.smak.connect') // '';
            ($job_server_pid) = $link =~ /smak-jobserver-(\d+)\.port$/;
            print "Reusing job server" . ($job_server_pid ? " $job_server_pid" : '') . "\n"
                unless $silent_mode;
        }
    }

    unless ($job_server_reused) {
        # Port files of job-masters that no longer exist (killed, crashed).
        for my $pf (glob(get_port_file_dir() . "/smak-jobserver-*.port")) {
            my ($pid) = $pf =~ /smak-jobserver-(\d+)\.port$/ or next;
            unlink($pf) unless kill(0, $pid) || $!{EPERM};
        }

        # Token the job-master writes into its port file, so a stale file left by
        # an earlier job-master with the same PID is never mistaken for this one.
        our $port_token = sprintf('%d-%d-%06d', $$, time(), int(rand(1e6)));

        $job_server_pid = fork();
        die "Cannot fork job-master: $!\n" unless defined $job_server_pid;

        if ($job_server_pid == 0) {
            # Child - run job-master with full access to parsed Makefile data
            # This allows job-master to understand dependencies and parallelize intelligently
            # Note: Don't redirect STDIN/STDOUT/STDERR here - it breaks PTY-based
            # interactive tests. The parent handles stdio cleanup on exit.
            # Create new process group so SIGHUP from session leader exit doesn't
            # kill the job-server and its workers (needed for 'detach' to work)
            setpgrp(0, 0);
            set_process_name('smak-server');
            run_job_master($jobs, $RealBin);
            exit 99;  # Should never reach here
        }

        warn "Spawned job-master with PID $job_server_pid\n" if $ENV{SMAK_DEBUG};
        our $job_server_owner = $$;   # the process that must stop it (END below)

        # Wait for job-master to create port file
        my $port_dir = get_port_file_dir();
        my $port_file = "$port_dir/smak-jobserver-$job_server_pid.port";
        my $timeout = 10;
        my $start = time();
        until (-f $port_file && port_file_token($port_file) eq $port_token) {
            # Keep waiting while it is alive (slow under load), up to a cap
            if (time() - $start > $timeout) {
                my $w = waitpid($job_server_pid, WNOHANG);
                if ($w != 0 || time() - $start > 12 * $timeout) {
                    # say which: it died (and how), or it is alive but silent
                    my $why = $w == $job_server_pid
                        ? sprintf('job-master %d exited, status %d%s', $job_server_pid, $? >> 8, ($? & 127) ? ", signal " . ($? & 127) : '')
                        : $w < 0 ? "job-master $job_server_pid not waitable: $!"
                        : sprintf('job-master %d wrote no port file in %ds', $job_server_pid, time() - $start);
                    kill('TERM', $job_server_pid);   # don't leave an orphaned job-master behind
                    die "Job-master failed to start (no port file: $why)\n";
                }
            }
            select(undef, undef, undef, 0.1);
        }

        # Read master port from file (written atomically by the job-master)
        open(my $fh, '<', $port_file) or die "Cannot read port file: $!\n";
        my $observer_port = <$fh>;
        my $master_port = <$fh>;
        close($fh);
        die "Job-master wrote an incomplete port file $port_file\n"
            unless defined $master_port && $master_port =~ /^\d+$/m;
        chomp($observer_port, $master_port);

        $job_server_master_port = $master_port;  # Store for reconnection info
        warn "Job-master master port: $master_port\n" if $ENV{SMAK_DEBUG};

        # Connect to job-master (retry briefly; it may still be setting up)
        for my $try (1 .. 20) {
            $job_server_socket = IO::Socket::INET->new(
                PeerHost => '127.0.0.1',
                PeerPort => $master_port,
                Proto    => 'tcp',
                Timeout  => 10,
            ) and last;
            last unless kill(0, $job_server_pid);
            select(undef, undef, undef, 0.1);
        }
        unless ($job_server_socket) {
            my $err = $!;
            kill('TERM', $job_server_pid);   # don't leave an orphaned job-master behind
            die "Cannot connect to job-master: $err\n";
        }
    }

    $job_server_socket->autoflush(1);
    warn "Connected to job-master\n" if $ENV{SMAK_DEBUG};

    # Export job server address for child smak processes
    # Child smak processes will detect this and relay commands instead of spawning new job servers
    $ENV{SMAK_JOB_SERVER} = "127.0.0.1:$job_server_master_port";
    $ENV{SMAK_JOBS} = $jobs;  # Export job count for child smaks
    warn "Exported SMAK_JOB_SERVER=$ENV{SMAK_JOB_SERVER}, SMAK_JOBS=$jobs\n" if $ENV{SMAK_DEBUG};

    # Send environment to job-master
    for my $key (keys %ENV) {
        next if $key =~ /^(BASH_FUNC_|_)/;
        my $val = $ENV{$key};
        $val =~ s/\n/ /g;
        print $job_server_socket "ENV $key=$val\n";
    }
    print $job_server_socket "ENV_END\n";

    if ($wait) {
        # Wait for workers to be ready
        my $workers_ready = <$job_server_socket>;
        chomp $workers_ready if defined $workers_ready;
        die "$MKP: $1\n" if defined $workers_ready
                         && $workers_ready =~ /^JOBSERVER_NO_WORKERS\s*(.*)/;
        die "Job-master workers not ready\n" unless $workers_ready eq 'JOBSERVER_WORKERS_READY';
        warn "Job-master and all workers ready\n" if $ENV{SMAK_DEBUG};
    } else {
        # Don't wait - workers can connect asynchronously
        # Just wait for acknowledgment that environment was received
        my $ack = <$job_server_socket>;
        chomp $ack if defined $ack;
        if (!defined $ack) {
            die "$MKP: Job-master connection lost during worker startup\n";
        } elsif ($ack =~ /^JOBSERVER_NO_WORKERS\s*(.*)/) {
            die "$MKP: $1\n";
        } elsif ($ack ne 'JOBSERVER_WORKERS_READY') {
            # Put it back for later processing if it wasn't the ready message
            # This shouldn't happen, but handle gracefully
        }
        warn "Job-master started (workers will connect asynchronously)\n" if $ENV{SMAK_DEBUG};
    }
}

# A smak that exits without stop_job_server (a die, exit, or signal handled
# by die) stops the job-master it started and neither shut down nor detached:
# left running, it would hold the caller's terminal. Not in forked children.
END {
    our ($job_server_owner, $job_server_reused);
    if ($job_server_pid && $job_server_socket && !$job_server_reused
        && defined $job_server_owner && $job_server_owner == $$) {
        my $status = $?;
        kill('TERM', $job_server_pid);
        waitpid($job_server_pid, 0);
        $? = $status;
    }
}

sub stop_job_server {
    return unless $job_server_socket;

    our $job_server_reused;
    if ($job_server_reused) {
        # Not ours to stop: leave it running for the next reconnect.
        print $job_server_socket "DETACH\n";
        $job_server_socket->flush();
        $job_server_socket->shutdown(1);
        select(undef, undef, undef, 0.1);
        close($job_server_socket);
        $job_server_socket = undef;
        return;
    }

    # Send shutdown to job-master
    print $job_server_socket "SHUTDOWN\n";
    $job_server_socket->flush();

    # Wait for acknowledgment.  Output from jobs that finished just before
    # (e.g. recipes of relayed sub-makes) can still be queued ahead of it.
    while (defined(my $line = <$job_server_socket>)) {
        chomp $line;
        last if $line eq 'SHUTDOWN_ACK';
        if ($line =~ /^OUTPUT (.*)$/) {
            print "$1\n";   # recipe output: -s only silences command echo
            STDOUT->flush();
        } elsif ($line =~ /^ERROR (.*)$/) {
            warn "ERROR: $1\n";
        }
    }
    close($job_server_socket);
    $job_server_socket = undef;

    # Wait for job-master to exit
    if ($job_server_pid) {
        waitpid($job_server_pid, 0);
        $job_server_pid = undef;
    }
}

our @eval_lines;   # text produced by $(eval ...) waiting to be parsed
our %in_progress;
our @auto_retry_patterns;  # Patterns for automatic retry (e.g., "*.cc", "*.hh")
our %retry_counts;         # Track retry attempts per target
our %assumed_targets;      # Targets marked as already built (even if they don't exist)
our %learned_dep_orderings;  # Sticky cross-job dep orderings (dep_file => producing_target)

sub submit_job {
    my ($target, $command, $dir) = @_;

    unless ($job_server_socket) {
	warn "ERROR: no job server\n";
	return -1;
    }

    # Use dir-qualified key for in_progress tracking to handle same target name in different directories
    my $progress_key = "$dir\t$target";
    if (my $prog = $in_progress{$progress_key}) {
	if ("queued" eq $prog) {
	    dispatch_jobs(1);
	    $prog = $in_progress{$progress_key};
	    return 1 if ("queued" ne $prog);
	}
	return 2;
    }

    $in_progress{$progress_key} = "queued";

    warn "SUBMIT_JOB: target=$target, dir=$dir, command=$command\n" if $ENV{SMAK_DEBUG};

    # Send job to job-master via socket protocol
    print $job_server_socket "SUBMIT_JOB\n";
    print $job_server_socket "$target\n";
    print $job_server_socket "$dir\n";
    print $job_server_socket "$command\n";

    return 0;
}

# Strip command prefixes (@ for silent, - for ignore errors) and return flags
# Returns: ($cleaned_cmd, $silent, $ignore_errors)
sub strip_command_prefixes {
    my ($cmd) = @_;

    my $ignore_errors = 0;
    my $silent = 0;

    # Strip leading @ (silent) or - (ignore errors) prefixes; make looks
    # past leading whitespace (`$(if $(X),\<nl>    @echo ...)` expands to one)
    while ($cmd =~ s/^(?:[@+-]|\s+)//) {   # blanks may come between them too
        $silent = 1 if $& eq '@';
        $ignore_errors = 1 if $& eq '-';
    }

    return ($cmd, $silent, $ignore_errors);
}

# Compute full target path by combining prefix with target name
# The prefix accumulates as we recurse into subdirectories
# Example: prefix="ivlpp", target="lexor.o" => "ivlpp/lexor.o"
sub target_with_prefix {
    my ($target, $prefix) = @_;

    # If target is already an absolute path, return as-is
    return $target if $target =~ m{^/};

    # If no prefix, return target as-is
    return $target unless defined $prefix && $prefix ne '';

    # Combine prefix with target
    return "$prefix/$target";
}

# Check if a command should be handled as a built-in (fast in-process execution)
# rather than being sent to a worker. This includes:
# - Recursive smak/make -C calls
# - Simple built-in commands (rm, mkdir, echo, true, false, cd)
# - Compound rm commands
# Returns 1 if should be built-in, 0 otherwise
# Normalize "cd DIR && make/smak ..." to "make/smak -C DIR ..."
# This allows the recursive-make regex (which requires -C or -f) to match
# commands that use the cd-then-make pattern.
sub normalize_cd_make {
    my ($cmd) = @_;
    if ($cmd =~ /^cd\s+(\S+)\s+&&\s+(.*?\b(?:make|smak)\b.*)$/s) {
        my ($dir, $make_cmd) = ($1, $2);
        $dir =~ s/^['"]|['"]$//g;
        unless ($make_cmd =~ /\s-C\s/) {
            if ($make_cmd =~ /^(\S+)(\s+.*)$/) {
                return "$1 -C $dir$2";
            } elsif ($make_cmd =~ /^(\S+)$/) {
                return "$1 -C $dir";
            }
        }
    }
    return $cmd;
}

# True if a recipe invokes make or smak anywhere (not only as the first word,
# which is what is_recursive_make checks), e.g. automake's
# `fail=; ... $(MAKE) $(AM_MAKEFLAGS) all-am`.
sub runs_sub_make {
    my ($cmd) = @_;
    return 0 unless defined $cmd && length $cmd;
    my $make = $MV{MAKE} // '';
    return 1 if $make ne '' && $make !~ /^\$/ && index($cmd, $make) >= 0;
    return 1 if $cmd =~ m{(?:^|[\s;&|(`/])(?:g?make|smak(?:\.pl)?)(?:\s|$)};
    return 1 if $cmd =~ /\$[({]MAKE[)}]/;
    return 0;
}

# $(abspath) of one name: make it absolute against $base, then drop "."
# components, resolve ".." textually and squeeze repeated slashes.
sub text_abspath {
    my ($path, $base) = @_;
    $path = "$base/$path" unless $path =~ m{^/};
    my @out;
    for my $c (split m{/+}, $path) {
        next if $c eq '' || $c eq '.';
        if ($c eq '..') { pop @out; next; }
        push @out, $c;
    }
    return '/' . join('/', @out);
}

# True if a command (one && part of a recipe line) has shell syntax that a
# sub-make run in-process cannot honour: `make -C sub x || exit 1`,
# `make -C sub x; echo`, `make -C sub x > log`, `{ ...; }`, backquotes.
# Such a line goes to the shell, as with make. Quoted text and make
# variable references ($(V), ${V}) are not looked at.
sub has_shell_syntax {
    my ($cmd) = @_;
    return 0 unless defined $cmd;
    my $c = $cmd;
    $c =~ s/'[^']*'//g;
    $c =~ s/"(?:[^"\\]|\\.)*"//g;
    1 while $c =~ s/\$\$?[({][^(){}]*[)}]//g;
    return 1 if $c =~ /[;|<>`&(){}]/;
    return 0;
}

sub is_recursive_make {
    my ($cmd) = @_;
    return 0 unless defined $cmd;
    my $clean_cmd = $cmd;
    $clean_cmd =~ s/^[@+-]+//;
    $clean_cmd =~ s/^\s+|\s+$//g;
    for my $line (split(/\n/, $clean_cmd)) {
        $line =~ s/^\s*[@+-]+//;
        $line =~ s/^\s+|\s+$//g;
        next unless $line =~ /\S/;
        $line = normalize_cd_make($line);
        # Every && part must be a plain command: `$(MAKE) -C sub x || exit 1`
        # needs the shell (bugs.md: a $(MAKE) line going on in the shell)
        return 0 if grep { has_shell_syntax($_) } split /\s+&&\s+/, $line;
        # Match recursive make/smak invocations with -C or -f flags.
        # Patterns matched:
        #   make -f file target          (literal command)
        #   /path/to/smak -C dir         (absolute/relative path)
        #   $(MAKE) -f file target       (unexpanded make variable)
        #   ${MAKE} -f file target       (brace-style make variable)
        #   $(MAKE) $(MAKESILENT) -f ... (with interleaved variable refs)
        if ($line =~ m{^(?:perl\s+)?(?:(?:\.\.?/|/)?[\w/.-]*(?:smak(?:\.pl)?|make)|\$[(\{][^)\}]*(?:smak|make|MAKE)[^)\}]*[)\}])\s}) {
            # Command starts with a make/smak invocation — check for -C or -f
            # anywhere in the line (may follow other flags/variables like $(MAKESILENT))
            if ($line =~ /(?:\s|^)-[Cf]\s/) {
                return 1;
            }
        }
        last;
    }
    return 0;
}

sub is_builtin_command {
    my ($cmd) = @_;
    return 0 unless defined $cmd;
    return 0 if $cmd =~ /\x00BSNL\x00|\\\n/;   # continued lines need the shell

    # Strip command prefixes (make finds them after leading whitespace)
    my $clean_cmd = $cmd;
    $clean_cmd =~ s/^\s*[@+-]+//;
    $clean_cmd =~ s/^\s+|\s+$//g;

    # Recursive make/smak calls are builtins - the job-server forks directly
    # to process them, avoiding worker slot + shell process overhead
    return 1 if is_recursive_make($cmd);

    # Check for simple built-in commands
    # But NOT if the command contains shell redirections (>, >>, <, |, etc.)
    # because our builtin implementations can't handle those
    if ($clean_cmd =~ /[|><]/) {
        return 0;
    }
    # For multi-line commands, check each line — ALL must be builtins
    my @cmd_lines = split(/\n/, $clean_cmd);
    if (@cmd_lines > 1) {
        for my $line (@cmd_lines) {
            $line =~ s/^\s*[@+-]+//;
            $line =~ s/^\s+|\s+$//g;
            next unless $line =~ /\S/;
            return 0 if has_shell_syntax($line);
            my $first = (split(/\s+/, $line))[0] || '';
            unless ($first =~ /^(rm|mkdir|echo|true|false|cd|:)$/) {
                return 0;  # Non-builtin line found
            }
        }
        return 1;
    }
    my @words = split(/\s+/, $clean_cmd);
    my $first_cmd = $words[0] || '';
    # `true && $(MAKE) -C sub x` is not a builtin: execute_builtin would
    # refuse it, and under -j the recipe's later lines ran here at once
    # (bugs.md: the next line runs after a $(MAKE) line failed)
    if ($first_cmd =~ /^(rm|mkdir|echo|true|false|cd|:)$/ && !has_shell_syntax($clean_cmd)) {
        return 1;
    }

    # Check for compound rm commands like (rm -f x || true) && (rm -f y || true)
    # But NOT if the command contains && or ; with non-builtin commands
    if ($clean_cmd =~ /^\s*\(?\s*rm\s/ && $clean_cmd !~ /\s(?:&&|;)\s/) {
        return 1;
    }

    return 0;
}

# Execute a command using built-in Perl functions instead of shell
# Returns exit code (0 = success, non-zero = failure, undef = not a built-in)
our $builtin_before_hook;  # default $before for execute_builtin (local-ised)
sub execute_builtin {
    # $before: called once the builtin has accepted the command, just
    # before it acts (the job-master echoes the recipe line there).
    my ($cmd, $before) = @_;
    $before //= $builtin_before_hook;

    # Strip leading @ (silent) or - (ignore errors) prefixes
    my $ignore_errors = 0;
    my $silent = 0;
    ($cmd, $silent, $ignore_errors) = strip_command_prefixes($cmd);

    $cmd =~ s/^\s+|\s+$//g;  # Trim whitespace

    # Plain words only: shell operators, substitutions and escapes mean the
    # line needs a real shell (see SmakWorker::execute_builtin).
    return undef if $cmd =~ /[;&|<>`(){}\\\n]/ || ($cmd =~ /\$/ && $cmd !~ /^echo\b/);

    # Parse command and arguments
    my @parts = split(/\s+/, $cmd);
    my $command = shift @parts;

    return undef unless defined $command;  # Empty command
    my $go = sub { $before->() if $before; $before = undef; };

    # rm [-f] [-r] [-rf] <files...>
    if ($command eq 'rm') {
        $go->();
        my $force = 0;
        my $recursive = 0;
        my @files;

        for my $arg (@parts) {
            if ($arg eq '-f') {
                $force = 1;
            } elsif ($arg eq '-r' || $arg eq '-R') {
                $recursive = 1;
            } elsif ($arg eq '-rf' || $arg eq '-fr') {
                $force = 1;
                $recursive = 1;
            } else {
                push @files, glob($arg);  # Expand wildcards
            }
        }

        for my $file (@files) {
            if (-d $file) {
                if ($recursive) {
                    remove_tree($file, {error => \my $err});
                    if (@$err && !$force) {
                        print STDERR "rm: cannot remove '$file': $!\n" unless $silent;
                        return 1 unless $ignore_errors;
                    }
                } else {
                    print STDERR "rm: cannot remove '$file': Is a directory\n" unless $silent;
                    return 1 unless $force || $ignore_errors;
                }
            } elsif (-e $file || -l $file) {   # -l: a dangling symlink
                unless (unlink($file)) {
                    print STDERR "rm: cannot remove '$file': $!\n" unless $silent;
                    return 1 unless $force || $ignore_errors;
                }
            } elsif (!$force) {
                print STDERR "rm: cannot remove '$file': No such file or directory\n" unless $silent;
                return 1 unless $ignore_errors;
            }
        }
        return 0;
    }

    # mkdir [-p] <dirs...>
    elsif ($command eq 'mkdir') {
        $go->();
        my $parents = 0;
        my @dirs;

        for my $arg (@parts) {
            if ($arg eq '-p') {
                $parents = 1;
            } else {
                push @dirs, $arg;
            }
        }

        for my $dir (@dirs) {
            if (-d $dir) {
                # As the real mkdir: fine with -p, an error without it
                next if $parents;
                print STDERR "mkdir: cannot create directory '$dir': File exists\n";
                return 1 unless $ignore_errors;
                next;
            }
            if ($parents) {
                make_path($dir, {error => \my $err});
                if (@$err) {
                    print STDERR "mkdir: cannot create directory '$dir': $!\n" unless $silent;
                    return 1 unless $ignore_errors;
                }
            } else {
                unless (mkdir($dir)) {
                    print STDERR "mkdir: cannot create directory '$dir': $!\n" unless $silent;
                    return 1 unless $ignore_errors;
                }
            }
        }
        return 0;
    }

    # echo <text...>
    elsif ($command eq 'echo') {
        my $text = join(' ', @parts);
        # Leave anything the shell would treat specially to the shell:
        # metacharacters, escapes, options (-n/-e) and quoting other than a
        # single quoted word (quotes may protect runs of spaces).
        return undef if $text =~ /[>|<;&`\$\\*?\[\]{}~#]/;
        return undef if @parts && $parts[0] =~ /^-/;
        (my $orig = $cmd) =~ s/^echo\s+//;
        if ($orig =~ /["']/) {
            return undef unless $orig =~ /^"([^"]*)"$/ || $orig =~ /^'([^']*)'$/;
            $text = $1;
        } elsif ($orig =~ /\s\s/) {
            # unquoted: the shell collapses the spaces, as the join above does
        }
        $go->();
        if ($silent) {
        } elsif ($in_job_server && $Smak::master_socket && !tied(*STDOUT)) {
            # Keep order with the echoed recipe and the workers' output
            print {$Smak::master_socket} "OUTPUT $text\n";
        } else {
            print "$text\n";
        }
        return 0;
    }

    # true / : (no-op)
    elsif ($command eq 'true' || $command eq ':') {
        $go->();
        return 0;
    }

    # false
    elsif ($command eq 'false') {
        $go->();
        return $ignore_errors ? 0 : 1;
    }

    # cd <dir>
    elsif ($command eq 'cd') {
        $go->();
        my $dir = $parts[0] || $ENV{HOME};
        unless (chdir($dir)) {
            print STDERR "cd: $dir: $!\n" unless $silent;
            return 1 unless $ignore_errors;
        }
        return 0;
    }

    # mv [-f] <src> <dst>
    elsif ($command eq 'mv') {
        # Strip flags like -f
        my @files;
        for my $arg (@parts) {
            if ($arg =~ /^-/) {
                next;  # Skip flags
            } else {
                push @files, $arg;
            }
        }
        if (@files == 2) {
            $go->();
            my ($src, $dst) = @files;
            if (!rename($src, $dst)) {
                # rename() fails across filesystems; fall back to File::Copy::move
                require File::Copy;
                if (!File::Copy::move($src, $dst)) {
                    print STDERR "mv: cannot move '$src' to '$dst': $!\n" unless $silent;
                    return 1 unless $ignore_errors;
                }
            }
            return 0;
        }
        return undef;  # Can't handle multi-file mv, fall through
    }

    # make/smak -C dir [-f makefile] [VAR=val...] [targets...] - recursive make
    elsif ($command eq 'make' || $command eq 'smak' || $command =~ m{/(?:make|smak)(?:\.pl)?$}) {
        # In parallel mode, let the job server dispatch loop handle recursive make
        # $in_job_server: inside job server, $job_server_socket is undef but we still
        # need to defer to the async fork mechanism for parallel recursive makes
        return undef if ($job_server_socket || $in_job_server) && !$dry_run_mode;

        my $full_cmd = "$command " . join(' ', @parts);
        $full_cmd = normalize_cd_make($full_cmd);
        my ($sub_makefile, $sub_directory, $sub_vars_ref, @sub_targets) = parse_make_command($full_cmd);

        return undef unless $sub_directory;  # Only handle -C here; -f stays in build_target

        # Handle backticks in variable values
        if ($sub_vars_ref && %$sub_vars_ref) {
            for my $var (keys %$sub_vars_ref) {
                if ($sub_vars_ref->{$var} =~ /`/) {
                    if ($dry_run_mode) {
                        my $val = $sub_vars_ref->{$var};
                        my $expanded = `echo "$val"`;
                        chomp $expanded if defined $expanded;
                        $sub_vars_ref->{$var} = $expanded // $val;
                    } else {
                        return undef;  # Can't handle backticks in sequential mode
                    }
                }
            }
        }

        # Temp file for capture data from child (only used when capturing)
        my $capture_file;
        if ($capture_targets) {
            my $safe_dir = $sub_directory;
            $safe_dir =~ s{[/\s]}{_}g;
            $capture_file = "/tmp/smak_capture_${$}_${safe_dir}.dat";
        }

        my $pid = fork();
        if (!defined $pid) {
            warn "Warning: Could not fork for recursive make: $!\n";
            return undef;
        }

        if ($pid == 0) {
            # Child: discard parent rules, force sequential
            %fixed_rule = ();
            %fixed_deps = ();
            %pattern_rule = ();
            %pattern_deps = ();
            %pseudo_rule = ();
            %pseudo_deps = ();
            %suffix_rule = ();
            %suffix_deps = ();
            $job_server_socket = undef;
            $jobs = 0;

            if ($capture_targets) {
                $capture_targets = {};
            }

            if ($sub_vars_ref && %$sub_vars_ref) {
                for my $var (keys %$sub_vars_ref) {
                    set_cmd_var($var, $sub_vars_ref->{$var});
                }
            }

            # A recursive `make -C <subdir>` may target a build directory that a
            # prerequisite rule creates at build time (e.g. Verilator's
            #   obj_dbg: ; mkdir -p $@
            #   .../verilator_bin_dbg: obj_dbg ... ; $(MAKE) -C obj_dbg ...).
            # Real make builds the obj_dbg prerequisite (the mkdir) before running
            # the recipe, so the dir exists by the time it recurses. smak captures
            # the recursion during dry-run PLANNING — before any prereq has run —
            # so the dir does not exist yet and chdir would fail (breaking the
            # capture and hence the whole build). Create it so the sub-makefile
            # can be parsed; the real build re-uses the same directory.
            unless (-d $sub_directory) {
                require File::Path;
                File::Path::make_path($sub_directory);
            }
            chdir($sub_directory) or do {
                warn "Warning: Could not chdir to '$sub_directory': $!\n";
                exit(1);
            };

            $sub_makefile = default_makefile() unless $sub_makefile;
            set_cmd_goals(@sub_targets);
            eval { parse_makefile($sub_makefile); };
            if ($@) {
                warn "Warning: Could not parse '$sub_makefile' in '$sub_directory': $@\n";
                exit(1);
            }

            my $exit_code = 0;
            @intermediates_made = ();   # the parent's are the parent's to delete
            eval {
                if (@sub_targets) {
                    for my $sub_target (@sub_targets) {
                        build_target($sub_target, {}, 0);
                    }
                } else {
                    my $first_target = get_first_target($sub_makefile);
                    build_target($first_target, {}, 0) if $first_target;
                }
            };
            if ($@) {
                warn "Build failed in '$sub_directory': $@\n";
                $exit_code = 1;
            }

            remove_made_intermediates() unless $capture_targets;
            if ($capture_targets && $capture_file) {
                use Storable;
                Storable::nstore($capture_targets, $capture_file);
            }
            exit($exit_code);
        }

        # Parent: wait for child
        waitpid($pid, 0);
        my $child_exit = $? >> 8;

        # Merge captured data (prefix targets with sub_directory)
        if ($capture_targets && $capture_file && -f $capture_file) {
            use Storable;
            my $child_data = Storable::retrieve($capture_file);
            unlink($capture_file);
            if ($child_data) {
                for my $tgt (keys %$child_data) {
                    my $full_tgt = "$sub_directory/$tgt";
                    my $info = $child_data->{$tgt};
                    $capture_targets->{$full_tgt} = {
                        deps => [map { "$sub_directory/$_" } @{$info->{deps} || []}],
                        rule => $info->{rule} || '',
                        expanded_rule => $info->{expanded_rule} || '',
                        exec_dir => $info->{exec_dir} || $sub_directory,
                    };
                }
            }
        }

        return $child_exit;
    }

    # check-siblings <file1> <file2> ... - verify sibling files from compound target exist
    elsif ($command eq 'check-siblings') {
        my @missing;
        for my $file (@parts) {
            unless (-e $file) {
                push @missing, $file;
            }
        }
        if (@missing) {
            print STDERR "check-siblings: missing files: " . join(', ', @missing) . "\n" unless $silent;
            return 1 unless $ignore_errors;
        }
        return 0;
    }

    # Not a recognized built-in
    return undef;
}

# Try to execute a compound command (e.g., "(rm -f *.o || true) && (rm -f src/*.o || true)")
# as built-in operations without spawning a shell.
# Optimizes by combining multiple rm commands into a single operation.
# Returns: 0 on success, non-zero on error, undef if command cannot be handled as built-in
# Check if a command is purely builtin-executable (without actually running it).
# Returns 1 if the command can be handled by try_execute_compound_builtin, undef otherwise.
sub try_execute_compound_builtin_check {
    my ($cmd) = @_;
    return undef unless defined $cmd && $cmd =~ /\S/;

    return undef if $cmd =~ /`/;
    return undef if $cmd =~ /\$/;
    return undef if $cmd =~ /(?<!\|)\|(?!\|)/;
    return undef if $cmd =~ /[<>]/;
    return undef if $cmd =~ /;/;

    my @lines = split(/\n/, $cmd);
    for my $line (@lines) {
        my $clean = $line;
        $clean =~ s/^\s+|\s+$//g;
        next unless $clean =~ /\S/;
        $clean =~ s/^[@+-]+//;
        $clean =~ s/^\s+//;
        $clean =~ s/^\(\s*//;
        # Split on && and check each part
        for my $part (split /\s*&&\s*/, $clean) {
            $part =~ s/^\s*\(//;
            $part =~ s/\s*\|\|\s*true\s*\)\s*$//;
            $part =~ s/\)\s*$//;
            $part =~ s/^[@+-]+//;
            $part =~ s/^\s+|\s+$//g;
            my ($first) = split(/\s+/, $part);
            return undef unless defined $first && $first =~ /^(rm|mkdir|echo|true|false|cd|:|cp|mv|touch)$/;
        }
    }
    return 1;
}

sub try_execute_compound_builtin {
    my ($cmd, $silent_mode_flag) = @_;

    # Quick check: if command contains shell-specific features we can't handle, bail out
    # Commands should already have variables expanded when they reach here
    return undef if $cmd =~ /`/;                   # Backtick command substitution
    return undef if $cmd =~ /\$/;                  # Any variable (should be expanded already)
    return undef if $cmd =~ /(?<!\|)\|(?!\|)/;     # Single | (pipe), but allow || (or)
    return undef if $cmd =~ /[<>]/;                # Redirections
    return undef if $cmd =~ /;/;                   # Semicolon command separator

    # Handle multi-line commands by splitting on newlines first
    # Each line is a separate command that should be executed sequentially
    my @lines = split(/\n/, $cmd);
    if (@lines > 1) {
        # Pre-check: verify ALL lines can be handled before executing any.
        # Without this, earlier lines (e.g., echo) execute and then a later
        # non-builtin line (e.g., sleep) causes undef return — the worker
        # re-executes everything, duplicating the echo output.
        my @clean_lines;
        for my $line (@lines) {
            my $clean = $line;
            $clean =~ s/^\s+|\s+$//g;
            next unless $clean =~ /\S/;
            push @clean_lines, $clean;
            # Strip @ and - prefixes, then check first word
            my $check = $clean;
            $check =~ s/^[@+-]+//;
            $check =~ s/^\s+//;
            # Also strip leading ( for compound patterns like (rm -f x || true)
            $check =~ s/^\(\s*//;
            my ($first) = split(/\s+/, $check);
            unless (defined $first && $first =~ /^(rm|mkdir|echo|true|false|cd|:)$/) {
                return undef;
            }
        }
        # All lines validated - now execute
        for my $line (@clean_lines) {
            my $exit = try_execute_compound_builtin($line, $silent_mode_flag);
            return undef unless defined $exit;
            return $exit if $exit != 0;
        }
        return 0;  # All lines succeeded
    }

    # Split by && (respecting parentheses)
    my @parts;
    my $depth = 0;
    my $current = '';

    for my $char (split //, $cmd) {
        if ($char eq '(') {
            $depth++;
            $current .= $char;
        } elsif ($char eq ')') {
            $depth--;
            $current .= $char;
        } elsif ($depth == 0 && $current =~ /\&$/ && $char eq '&') {
            # Found && at depth 0
            $current =~ s/\&$//;  # Remove the first &
            $current =~ s/^\s+|\s+$//g;
            push @parts, $current if $current =~ /\S/;
            $current = '';
        } else {
            $current .= $char;
        }
    }
    $current =~ s/^\s+|\s+$//g;
    push @parts, $current if $current =~ /\S/;

    # Try to combine all parts into a single rm -f operation if possible
    # (rm -f x || true) && (rm -f y || true) => rm -f x y
    my @rm_patterns;
    my $all_rm_f = 1;

    for my $part (@parts) {
        my $inner_cmd = $part;

        # Handle (cmd || true) pattern - for rm -f this is redundant
        if ($part =~ /^\s*\((.+?)\s*\|\|\s*true\s*\)\s*$/) {
            $inner_cmd = $1;
        }
        # Handle (cmd) pattern - just unwrap
        elsif ($part =~ /^\s*\((.+)\)\s*$/) {
            $inner_cmd = $1;
        }

        # Strip @ and - prefixes
        $inner_cmd =~ s/^[@+-]+//;
        $inner_cmd =~ s/^\s+|\s+$//g;

        # Check if it's "rm -f <patterns>"
        if ($inner_cmd =~ /^rm\s+(-f|-rf|-fr)\s+(.+)$/) {
            my $flags = $1;
            my $patterns = $2;
            # For now, only optimize plain "rm -f" (not -rf)
            if ($flags eq '-f') {
                push @rm_patterns, split(/\s+/, $patterns);
            } else {
                $all_rm_f = 0;
                last;
            }
        } elsif ($inner_cmd eq 'true' || $inner_cmd eq ':') {
            # No-op, skip
        } else {
            $all_rm_f = 0;
            last;
        }
    }

    # If all parts were "rm -f", execute as single operation
    if ($all_rm_f && @rm_patterns > 0) {
        print STDERR "DEBUG: Optimized compound rm -f: " . scalar(@rm_patterns) . " patterns\n" if $ENV{SMAK_DEBUG};

        # Expand globs and remove files
        for my $pattern (@rm_patterns) {
            my @files = glob($pattern);
            for my $file (@files) {
                if (-l $file || (-e $file && !-d $file)) {   # -l: also a dangling symlink
                    unlink($file);  # Ignore errors (like rm -f)
                }
            }
        }
        return 0;
    }

    # Pre-check: verify ALL parts can be handled before executing any.
    # Same rationale as the multi-line pre-check above: without this,
    # earlier builtins (echo) execute, then a non-builtin causes undef
    # return, and the worker re-executes everything including the echo.
    for my $part (@parts) {
        my $inner = $part;
        if ($part =~ /^\s*\((.+?)\s*\|\|\s*true\s*\)\s*$/) {
            $inner = $1;
        } elsif ($part =~ /^\s*\((.+)\)\s*$/) {
            $inner = $1;
        }
        $inner =~ s/^[@+-]+//;
        $inner =~ s/^\s+|\s+$//g;
        my ($first) = split(/\s+/, $inner);
        unless (defined $first && $first =~ /^(rm|mkdir|echo|true|false|cd|:)$/) {
            return undef;
        }
    }

    # Fall back to executing parts individually (all pre-validated above)
    for my $part (@parts) {
        my $ignore_errors = 0;
        my $inner_cmd = $part;

        # Handle (cmd || true) pattern - means ignore errors
        if ($part =~ /^\s*\((.+?)\s*\|\|\s*true\s*\)\s*$/) {
            $inner_cmd = $1;
            $ignore_errors = 1;
        }
        # Handle (cmd) pattern - just unwrap
        elsif ($part =~ /^\s*\((.+)\)\s*$/) {
            $inner_cmd = $1;
        }

        # Strip @ and - prefixes
        my $silent = 0;
        while ($inner_cmd =~ s/^[@+-]//) {
            $silent = 1 if $& eq '@';
            $ignore_errors = 1 if $& eq '-';
        }
        $inner_cmd =~ s/^\s+|\s+$//g;

        # Try to execute as built-in
        my $exit = execute_builtin($inner_cmd);

        if (!defined $exit) {
            # Not a built-in, can't handle this compound command
            return undef;
        }

        if ($exit != 0 && !$ignore_errors) {
            # Command failed and we're not ignoring errors
            return $exit;
        }
    }

    return 0;  # All parts executed successfully
}

sub execute_command_sequential {
    my ($target, $command, $dir) = @_;
    $command = unescape_dollars($command);

    warn "DEBUG[" . __LINE__ . "]: execute_command_sequential: target='$target' command='$command'\n" if $ENV{SMAK_DEBUG};

    my $old_dir;
    if ($dir && $dir ne '.') {
        use Cwd 'getcwd';
        $old_dir = getcwd();
        warn "DEBUG[" . __LINE__ . "]: Changing to directory: $dir\n" if $ENV{SMAK_DEBUG};
        chdir($dir) or die "Cannot chdir to $dir: $!\n";
    }

    # Check if command has recursive smak/make -C or -f calls
    # Even if mixed with other commands, we can optimize the recursive parts
    my @command_parts = split(/\s+&&\s+/, $command);
    my @recursive_calls;
    my @non_recursive_parts;
    my $found_non_recursive = 0;

    for my $part (@command_parts) {
        $part =~ s/^\s+|\s+$//g;  # Trim whitespace
        $part =~ s/^[@+-]+//;      # Strip @ (silent) and - (ignore errors) prefixes
        if (has_shell_syntax($part)) {
            # `smak -C sub x || { ...; }`: the shell runs it, not us
            $found_non_recursive = 1;
            push @non_recursive_parts, $part;
            next;
        }
        # Match: smak -C <dir> <target> or make -C <dir> <target>
        # Also match relative paths like ../smak or ./smak
        # Also match shell variable syntax like ${USR_SMAK_SCRIPT:-smak}
        # Allow optional flags (like -j4) between smak and -C
        if ($part =~ m{^(?:perl\s+)?(?:(?:\.\.?/|/)?[\w/.-]*(?:smak(?:\.pl)?|make)|\$\{[^\}]*(?:smak|make)[^\}]*\})(?:\s+-\S+)*\s+-C\s+(\S+)\s+(.+)$}) {
            if (!$found_non_recursive) {
                push @recursive_calls, { dir => $1, target => $2, type => 'C' };
            } else {
                # Recursive call after non-recursive command - can't optimize safely
                @recursive_calls = ();
                last;
            }
        # Match: smak -f <makefile> <target> or perl /path/smak.pl -f <makefile> <target>
        } elsif ($part =~ m{^(?:perl\s+)?(?:(?:\.\.?/|/)?[\w/.-]*(?:smak(?:\.pl)?|make)|\$\{[^\}]*(?:smak|make)[^\}]*\})(?:\s+-\S+)*\s+-f\s+(\S+)\s+(.+)$}) {
            if (!$found_non_recursive) {
                push @recursive_calls, { makefile => $1, target => $2, type => 'f' };
            } else {
                # Recursive call after non-recursive command - can't optimize safely
                @recursive_calls = ();
                last;
            }
        } elsif ($part eq 'true' || $part eq ':' || $part eq '') {
            # Ignore no-op commands - they don't affect optimization
            next;
        } else {
            # Non-recursive command found
            $found_non_recursive = 1;
            push @non_recursive_parts, $part;
        }
    }

    # If we found recursive calls at the start, optimize them
    if (@recursive_calls > 0) {
        warn "DEBUG[" . __LINE__ . "]: Detected " . scalar(@recursive_calls) . " recursive build(s) in chain\n" if $ENV{SMAK_DEBUG};

        # Check if built-in optimizations are disabled (for testing)
        # In relay capture mode, skip in-process builds - the recursive make
        # command stays as an opaque command in the captured target's rule,
        # to be executed by workers which spawn further child relays
        # A sequential build runs them as sub-makes, as make does (MAKELEVEL,
        # MAKEFLAGS, smak[N]: messages); -n and the job-master fork them here.
        if ($ENV{SMAK_NO_BUILTINS} || $relay_capture_mode
            || !($dry_run_mode || $job_server_socket || $in_job_server)) {
            warn "DEBUG[" . __LINE__ . "]: Skipping in-process optimization" .
                 ($relay_capture_mode ? " (relay capture mode)" : " (SMAK_NO_BUILTINS)") . "\n" if $ENV{SMAK_DEBUG};
            # Fall through to spawn subprocess
        } else {
            # Handle recursive calls by forking disposable children
            use Cwd 'getcwd';
            my $saved_dir = getcwd();
            my $error;

            eval {
                for my $call (@recursive_calls) {
                    my $subtarget = $call->{target};

                    STDOUT->flush();
                    my $pid = fork();
                    die "Cannot fork for recursive make: $!\n" unless defined $pid;

                    if ($pid == 0) {
                        # Child: disposable process handles sub-makefile.
                        # `show P=abc -s`: P=abc is a command-line variable of
                        # the sub-make, not a goal (bugs.md: under -j a variable
                        # given on a $(MAKE) line arrived empty)
                        my (undef, undef, $sub_vars, @goals) = parse_make_command("smak $subtarget");
                        for my $var (keys %{$sub_vars || {}}) {
                            set_cmd_var($var, $sub_vars->{$var});
                        }
                        set_cmd_goals(@goals);
                        if ($call->{type} eq 'C') {
                            my $subdir = $call->{dir};
                            my $abs_subdir = $subdir =~ m{^/} ? $subdir : "$saved_dir/$subdir";
                            chdir($abs_subdir) or die "Cannot chdir to $abs_subdir: $!\n";
                            parse_makefile(default_makefile());
                        } elsif ($call->{type} eq 'f') {
                            my $sub_makefile = $call->{makefile};
                            die "Makefile '$sub_makefile' not found\n" unless -f $sub_makefile;
                            parse_makefile($sub_makefile);
                            $makefile = $sub_makefile;
                        }
                        if ($job_server_socket) {
                            # Our connection belongs to the parent: its job-master
                            # would look these targets up in the parent's makefile
                            # (redis's `(cd ../tests/modules && make clean)` never
                            # ran). Relay them like a sub-smak would.
                            undef $job_server_socket;
                            if ($ENV{SMAK_JOB_SERVER}) {
                                my $rc = relay_to_job_server(@goals);
                                exit($rc) if defined $rc;
                            }
                            $jobs = 0;
                        }
                        @goals = (get_first_target($makefile)) unless @goals;
                        build_target($_) for grep { defined } @goals;
                        exit(0);
                    }

                    # Parent: wait for child
                    waitpid($pid, 0);
                    if ($? != 0) {
                        die "Recursive make failed (exit " . ($? >> 8) . ")\n";
                    }
                }
            };

            $error = $@;

            # If there are non-recursive commands after recursive ones, execute them
            if (!$error && @non_recursive_parts > 0) {
                warn "DEBUG[" . __LINE__ . "]: Executing " . scalar(@non_recursive_parts) . " remaining command(s)\n" if $ENV{SMAK_DEBUG};

                # Try to execute each command as a built-in first
                for my $cmd_part (@non_recursive_parts) {
                    my $builtin_exit = execute_builtin($cmd_part);

                    if (defined $builtin_exit) {
                        # Command was handled as built-in
                        if ($builtin_exit != 0) {
                            $error = "$MKP: *** [" . err_target($target) . "] Error $builtin_exit\n";
                            last;
                        }
                    } else {
                        # Not a built-in, execute via fork/pipe to capture output
                        warn "DEBUG[" . __LINE__ . "]: Executing via shell: $cmd_part\n" if $ENV{SMAK_DEBUG};

                        my $pid = open(my $cmd_fh, '-|', "{ $cmd_part\n} 2>&1; echo EXIT_STATUS=\$?");
                        if (!defined $pid) {
                            $error = "Cannot execute command: $!\n";
                            last;
                        }

                        # Stream output line by line
                        my $shell_exit;
                        while (my $line = <$cmd_fh>) {
                            if ($line =~ /^EXIT_STATUS=(\d+)$/) {
                                $shell_exit = $1;
                                next;
                            }
                            print STDOUT $line;
                            print $log_fh $line if $report_mode && $log_fh;
                        }
                        close($cmd_fh);
                        # No marker: see marker_missing_status
                        $shell_exit //= marker_missing_status($?);

                        if ($shell_exit != 0) {
                            $error = "$MKP: *** [" . err_target($target) . "] Error $shell_exit\n";
                            last;
                        }
                    }
                }
            }

            chdir($old_dir) if $old_dir;

            if ($error) {
                die $error;
            }

            warn "DEBUG[" . __LINE__ . "]: In-process recursive builds and remaining commands complete\n" if $ENV{SMAK_DEBUG};
            return 0;
        }
    }

    # Assert that we should be using built-in optimizations (for testing)
    if ($ENV{SMAK_ASSERT_NO_SPAWN} && @recursive_calls > 0) {
        die "SMAK_ASSERT_NO_SPAWN: About to spawn subprocess for recursive build, but built-in should be used\n" .
            "Command: $command\n" .
            "Recursive calls detected: " . scalar(@recursive_calls) . "\n" .
            "Targets: " . join(", ", map { "$_->{dir}/$_->{target}" } @recursive_calls) . "\n";
    }

    # Execute command
    warn "DEBUG[" . __LINE__ . "]: About to execute command\n" if $ENV{SMAK_DEBUG};

    # Strip command prefixes (@ for silent, - for ignore errors)
    my ($clean_command, $cmd_silent, $ignore_errors) = strip_command_prefixes($command);

    # In dry-run mode, skip execution - caller (build_target) already printed the command
    if ($dry_run_mode) {
        chdir($old_dir) if $old_dir;
        return 0;
    }

    # Execute command as a pipe to stream output in real-time
    # Redirect stderr to stdout and append exit status marker
    # `{ ...<newline>}`: a trailing `# comment` in the recipe (redis lua's
    # `$(AR) $@ $(OBJS)	# DLL needs ...`) must not comment out the marker
    my $pid = open(my $cmd_fh, '-|', "{ $clean_command\n} 2>&1; echo EXIT_STATUS=\$?");
    if (!defined $pid) {
        die "Cannot execute command: $!\n";
    }

    # Stream output line by line as it comes in
    my $exit_code;   # from the EXIT_STATUS marker
    while (my $line = <$cmd_fh>) {
        # Check for exit status marker
        if ($line =~ /^EXIT_STATUS=(\d+)$/) {
            $exit_code = $1;
            next;  # Don't print the marker
        }
        # Always print command output - @ prefix only affects command echo, not output
        print STDOUT $line;
        print $log_fh $line if $report_mode && $log_fh;
    }

    close($cmd_fh);
    # No marker: see marker_missing_status
    $exit_code //= marker_missing_status($?);

    warn "DEBUG[" . __LINE__ . "]: Command executed, exit_code=$exit_code\n" if $ENV{SMAK_DEBUG};

    if ($exit_code != 0 && $ignore_errors && !$silent_mode) {   # -s hides it, as in make
        print STDERR "$MKP: [" . err_target($target) . "] Error $exit_code (ignored)\n";
    }
    if ($exit_code != 0 && !$ignore_errors) {
        my $err_msg = "$MKP: *** [" . err_target($target) . "] Error $exit_code\n" . delete_on_error($target);
        # stderr only, once: the die below is printed by smak.pl
        print $log_fh $err_msg if $report_mode && $log_fh;
        chdir($old_dir) if $old_dir;
        die $err_msg;
    }

    # Successfully built - clear from dirty files and stale cache
    if (exists $Smak::dirty_files{$target}) {
        delete $Smak::dirty_files{$target};
        warn "DEBUG[" . __LINE__ . "]: Cleared '$target' from dirty files after successful build\n" if $ENV{SMAK_DEBUG};
    }
    if (exists $Smak::stale_targets_cache{$target}) {
        delete $Smak::stale_targets_cache{$target};
        warn "DEBUG[" . __LINE__ . "]: Cleared '$target' from stale cache after successful build\n" if $ENV{SMAK_DEBUG};
    }

    chdir($old_dir) if $old_dir;
    warn "DEBUG[" . __LINE__ . "]: execute_command_sequential complete\n" if $ENV{SMAK_DEBUG};
}

# The makefile GNU make would read in the current directory.
sub default_makefile {
    return (grep { -f $_ } qw(GNUmakefile makefile Makefile))[0] // 'Makefile';
}

sub set_cmd_var {
    my ($var, $value, $simple) = @_;
    @cmd_var_order = grep { $_ ne $var } @cmd_var_order;
    push @cmd_var_order, $var;
    $cmd_var_simple{$var} = $simple ? 1 : 0;
    $cmd_vars{$var} = $value;
}

sub get_cmd_vars {
    return \%cmd_vars;
}

# A command-line variable definition, as GNU make takes them: VAR=value,
# VAR:=value (also ::= and :::=), VAR+=value, VAR?=value. Returns
# (name, value, simple) or ().
sub cmdline_var_def {
    my ($w) = @_;
    return () unless $w =~ /^([^\s=:#+?!]+?)\s*(:::=|::=|:=|\+=|\?=|!=|=)(.*)$/s;
    my ($name, $op, $value) = ($1, $2, $3);
    return ($name, $value, ($op eq ':=' || $op eq '::=') ? 1 : 0);
}

# ---------------------------------------------------------------------------
# GNU make's switches and $(MAKEFLAGS)
#
# The table is GNU make 4.4.1's (main.c switches[]) in its order, which is
# the order MAKEFLAGS lists them in. Fields: name (letter or long name),
# type, other long names, env (may come from MAKEFLAGS), toenv (goes into
# MAKEFLAGS). 'off:X' switches clear flag X (-S clears -k). The command
# line and the environment's MAKEFLAGS are origin 'cmd'; MAKEFLAGS set in a
# makefile is origin 'file' and cannot undo -k/-S, -s/--no-silent,
# -w/--no-print-directory given by 'cmd'.
our @SWITCHES = (
    ['b', 'ignore', [], 0, 0],
    ['B', 'flag', ['always-make'], 1, 1],
    ['d', 'flag', [], 1, 1],
    ['e', 'flag', ['environment-overrides'], 1, 1],
    ['E', 'list', ['eval'], 1, 0],
    ['h', 'flag', ['help'], 0, 0],
    ['i', 'flag', ['ignore-errors'], 1, 1],
    ['k', 'flag', ['keep-going'], 1, 1],
    ['L', 'flag', ['check-symlink-times'], 1, 1],
    ['m', 'ignore', [], 0, 0],
    ['n', 'flag', ['just-print', 'dry-run', 'recon'], 1, 1],
    ['p', 'flag', ['print-data-base'], 1, 1],
    ['q', 'flag', ['question'], 1, 1],
    ['r', 'flag', ['no-builtin-rules'], 1, 1],
    ['R', 'flag', ['no-builtin-variables'], 1, 1],
    ['s', 'flag', ['silent', 'quiet'], 1, 1],
    ['S', 'off:k', ['no-keep-going', 'stop'], 1, 1],
    ['t', 'flag', ['touch'], 1, 1],
    ['v', 'flag', ['version'], 1, 0],
    ['w', 'flag', ['print-directory'], 1, 1],
    ['C', 'list', ['directory'], 0, 0],
    ['f', 'list', ['file', 'makefile'], 0, 0],
    ['I', 'list', ['include-dir'], 1, 1],
    ['j', 'int', ['jobs'], 1, 1],
    ['l', 'float', ['load-average', 'max-load'], 1, 1],
    ['o', 'list', ['old-file', 'assume-old'], 0, 0],
    ['O', 'string', ['output-sync'], 1, 1],
    ['W', 'list', ['what-if', 'new-file', 'assume-new'], 0, 0],
    ['debug', 'list', [], 1, 1],
    ['jobserver-auth', 'string', [], 1, 1],
    ['trace', 'flag', [], 1, 1],
    ['no-print-directory', 'off:w', [], 1, 1],
    ['warn-undefined-variables', 'flag', [], 1, 1],
    ['sync-mutex', 'string', [], 1, 1],
    ['no-silent', 'off:s', [], 1, 1],
    ['jobserver-fds', 'string', [], 1, 0],
    ['temp-stdin', 'list', [], 0, 0],
    ['shuffle', 'string', [], 1, 1],
    ['jobserver-style', 'string', [], 1, 0],
);
# Switches whose argument may be left out, and the value it then has.
our %SWITCH_NOARG = (j => '', l => '', O => 'target', debug => 'basic', shuffle => 'random');
our (%SWITCH_BY_NAME, %switch, %switch_specified, %switch_origin);
for my $s (@SWITCHES) {
    $SWITCH_BY_NAME{$s->[0]} = $s;
    $SWITCH_BY_NAME{$_} = $s for @{$s->[2]};
}
my %SWITCH_RANK = (file => 1, cmd => 2);

# The value a switch sets: flags and their 'off:' twins share one key.
sub switch_key {
    my ($s) = @_;
    return $s->[1] =~ /^off:(.+)$/ ? $1 : $s->[0];
}

# Is switch letter/name X on (flags) or set (others)?
sub switch_on {
    my ($name) = @_;
    my $v = $switch{$name};
    return ref $v ? scalar(@$v) : ($v // 0);
}

sub switch_value { return $switch{$_[0]}; }

# Set one switch, as decode_switches does; returns 0 if it was ignored.
sub set_switch {
    my ($s, $arg, $origin) = @_;
    my $key = switch_key($s);
    my $doit = $origin eq 'cmd' || ($s->[3] && ($key !~ /^[ksw]$/ || !defined $switch_origin{$key}
                        || $SWITCH_RANK{$origin} >= $SWITCH_RANK{$switch_origin{$key}}));
    return 0 unless $doit;
    $switch_specified{$s->[0]} = 1;
    my $type = $s->[1];
    if ($type eq 'ignore') {
    } elsif ($type eq 'flag' || $type =~ /^off:/) {
        $switch{$key} = $type eq 'flag' ? 1 : 0;
        $switch_origin{$key} = $origin if $key =~ /^[ksw]$/;
    } elsif ($type eq 'list') {
        my $l = $switch{$key} //= [];
        push @$l, $arg unless grep { $_ eq $arg } @$l;   # duplicates are dropped
    } else {
        $switch{$key} = $arg;
    }
    return 1;
}

# Decode GNU make switches in @words (a command line, or MAKEFLAGS split into
# words). Returns the other words: variable definitions and goals. Unknown
# switches: an error message for the command line (returned in $$bad),
# ignored from MAKEFLAGS.
sub decode_switch_words {
    my ($words, $origin, $bad) = @_;
    my @rest;
    my @w = @$words;
    while (@w) {
        my $a = shift @w;
        if ($a eq '--') { push @rest, @w; last; }
        if ($a eq '-' || $a !~ /^-/) { push @rest, $a unless $a eq '-'; next; }
        if ($a =~ /^--([^=]+)(?:=(.*))?$/s) {
            my ($name, $val) = ($1, $2);
            my $s = $SWITCH_BY_NAME{$name};
            if (!$s || length($name) == 1) {
                # a unique prefix of a long name, as getopt_long allows
                my @m = grep { length($_) > 1 && index($_, $name) == 0 } keys %SWITCH_BY_NAME;
                my %uniq = map { $SWITCH_BY_NAME{$_} => $SWITCH_BY_NAME{$_} } @m;
                $s = (values %uniq)[0] if keys %uniq == 1;
            }
            if (!$s) { $$bad .= "unrecognized option '--$name'\n" if $bad; next; }
            my $type = $s->[1];
            if ($type eq 'flag' || $type =~ /^off:/ || $type eq 'ignore') {
                set_switch($s, undef, $origin);
            } elsif (defined $val) {
                set_switch($s, $val, $origin);
            } elsif (exists $SWITCH_NOARG{$s->[0]}) {
                set_switch($s, $SWITCH_NOARG{$s->[0]}, $origin);
            } elsif (@w) {
                set_switch($s, shift @w, $origin);
            } else {
                $$bad .= "option '--$name' requires an argument\n" if $bad;
            }
            next;
        }
        # a bundle of short switches: -iks, -Ifoo, -j4
        my $i = 1;
        while ($i < length $a) {
            my $c = substr($a, $i, 1);
            my $s = $SWITCH_BY_NAME{$c};
            if (!$s || length($s->[0]) > 1) { $$bad .= "invalid option -- '$c'\n" if $bad; $i++; next; }
            my $type = $s->[1];
            if ($type eq 'flag' || $type =~ /^off:/ || $type eq 'ignore') {
                set_switch($s, undef, $origin);
                $i++;
                next;
            }
            my $rest = substr($a, $i + 1);
            if (exists $SWITCH_NOARG{$c}) {
                if ($rest eq '' && ($c eq 'j' || $c eq 'l') && @w && $w[0] =~ /^\d+(?:\.\d*)?$/) {
                    $rest = shift @w;   # `-j 4`
                }
                set_switch($s, $rest eq '' ? $SWITCH_NOARG{$c} : $rest, $origin);
            } elsif ($rest ne '') {
                set_switch($s, $rest, $origin);
            } elsif (@w) {
                set_switch($s, shift @w, $origin);
            } else {
                $$bad .= "option requires an argument -- '$c'\n" if $bad;
            }
            last;
        }
    }
    return @rest;
}

# Split a MAKEFLAGS value into words as decode_env_switches does ('\'
# quotes the next character), with a '-' put before a first word of
# letters.
sub makeflags_words {
    my ($value) = @_;
    $value =~ s/^\s+//;
    return () if $value eq '';
    my @words = ('');
    while ($value =~ /\G(?:\\(.)|([ \t]+)|(.))/gs) {
        if (defined $2) { push @words, ''; }
        else { $words[-1] .= defined $1 ? $1 : $3; }
    }
    pop @words if $words[-1] eq '';
    $words[0] = "-$words[0]" if @words && $words[0] !~ /^-/ && $words[0] !~ /=/;
    return @words;
}

# Decode a MAKEFLAGS value's switches; returns the words after the switches.
sub decode_makeflags {
    my ($value, $origin) = @_;
    return decode_switch_words([makeflags_words($value)], $origin);
}

# A word for MAKEFLAGS: blanks and '\' escaped, '$' doubled (quote_for_env).
sub quote_for_env {
    my ($s) = @_;
    $s =~ s/([\\ \t])/\\$1/g;
    $s =~ s/\$/\$\$/g;
    return $s;
}

# The switches part of MAKEFLAGS, as define_makeflags writes it: the
# letters of argument-less switches first, then the others as words.
sub makeflags_switches {
    my (@letters, @words);
    for my $s (@SWITCHES) {
        next unless $s->[4];
        my ($name, $type) = @$s;
        my $key = switch_key($s);
        my $short = length($name) == 1;
        my $opt = $short ? "-$name" : "--$name";
        if ($type eq 'flag') {
            next unless $switch{$key};
            if ($short) { push @letters, $name } else { push @words, $opt }
        } elsif ($type =~ /^off:/) {
            next unless $switch_specified{$name} && !$switch{$key};
            if ($short) { push @letters, $name } else { push @words, $opt }
        } elsif ($type eq 'list') {
            for my $v (@{$switch{$key} || []}) {
                push @words, $v eq '' ? $opt : $opt . ($short ? '' : '=') . quote_for_env($v);
            }
        } elsif ($type eq 'int' || $type eq 'float' || $type eq 'string') {
            my $v = $switch{$key};
            next unless defined $v;
            next if $type eq 'int' && $v eq '1';
            push @words, $v eq '' ? $opt : $opt . ($short ? '' : '=') . quote_for_env($v);
        }
    }
    my $flags = join('', @letters);
    $flags .= ' ' . join(' ', @words) if @words;
    return $flags;   # " -Ifoo" with a leading blank when there are no letters
}

# The command-line variables as MAKEOVERRIDES lists them: newest first,
# ':=' for simply expanded ones.
sub makeoverrides_value {
    my @out;
    for my $name (reverse @cmd_var_order) {
        next unless exists $cmd_vars{$name};
        push @out, quote_for_env($name) . ($cmd_var_simple{$name} ? ':=' : '=')
            . quote_for_env($cmd_vars{$name});
    }
    return join(' ', @out);
}

# (Re)define MFLAGS, MAKEFLAGS and MAKEOVERRIDES from the switches, and
# MAKEFLAGS in the environment ($(shell) and recipes see it).
sub define_makeflags {
    my $flags = makeflags_switches();
    $MV{MFLAGS} = $flags eq '' ? '' : $flags =~ /^ / ? substr($flags, 1) : "-$flags";
    my $mf = $flags;
    if (@cmd_var_order) {
        $MV{MAKEOVERRIDES} = transform_make_vars(makeoverrides_value())
            unless $makeoverrides_set;
        $mf .= ' -- $(MAKEOVERRIDES)' if ($MV{MAKEOVERRIDES} // '') ne '';
    }
    $MV{MAKEFLAGS} = transform_make_vars($mf);
    $ENV{MAKEFLAGS} = expand_vars('$(MAKEFLAGS)');
    delete $ENV{MAKEFLAGS} if $ENV{MAKEFLAGS} eq '';
    $ENV{MFLAGS} = $MV{MFLAGS};
}

# A makefile assigned MAKEFLAGS: its switches take effect now (reset_makeflags).
sub reset_makeflags {
    my $value = expand_vars('$(MAKEFLAGS)');
    decode_makeflags($value, 'file');
    define_makeflags();
    apply_switch_modes();
}

# After the makefiles are read (main.c): -R implies -r, and MAKEFLAGS is
# defined again from the switches (a makefile's own value is replaced).
sub finish_makeflags {
    $switch{r} = 1 if $switch{R};
    define_makeflags();
    apply_switch_modes();
}

# Make what the switches say smak's settings.
sub apply_switch_modes {
    $silent_mode = 1 if $switch{s};
    $silent_mode = 0 if defined $switch{s} && !$switch{s} && $switch_specified{'no-silent'};
    $keep_going = $switch{k} ? 1 : 0 if defined $switch{k};
    $dry_run_mode = 1 if $switch{n};
}

# The goals of this invocation, for $(MAKECMDGOALS). Set before the makefile
# is parsed: it may test them (`MAKECMDGOALS ?= all`).
sub set_cmd_goals {
    @cmd_goals = @_;
}

# The environment variables that are make variables: all of them, except
# those make defines itself and those smak and the shell change from one
# invocation to the next (a cached parse is valid for one environment).
sub importable_env {
    my %env;
    for my $name (keys %ENV) {
        next unless $name =~ /^[A-Za-z_][A-Za-z0-9_]*$/ && $name ne '_';
        next if $name =~ /^(?:MAKE|MAKEFLAGS|MFLAGS|MAKELEVEL|MAKECMDGOALS|MAKEFILE_LIST|SHELL|CURDIR|PWD|OLDPWD|SHLVL|USR_SMAK_OPT|SMAK_\w*)$/;
        $env{$name} = $ENV{$name};
    }
    return \%env;
}

# Digest of an environment as importable_env returns it. The cache file
# holds this, not the values.
sub env_signature {
    my ($env) = @_;
    require Digest::MD5;
    return Digest::MD5::md5_hex(join("\0", map { "$_=$env->{$_}" } sort keys %$env));
}

# Make the environment's variables make variables. parse_makefile calls this
# after setting the built-in defaults, which the environment overrides, and
# before reading the makefile, whose assignments override the environment.
# $only_missing: after loading a cached parse, which leaves out the
# variables the makefile did not change.
sub import_environment {
    my ($only_missing) = @_;
    %env_vars = %{ importable_env() };
    for my $name (keys %env_vars) {
        next if $only_missing && exists $MV{$name};
        $MV{$name} = transform_make_vars($env_vars{$name});
    }
}

# True while $var has the value the environment gave it
sub is_env_value {
    my ($var) = @_;
    return exists $env_vars{$var} && exists $MV{$var}
        && $MV{$var} eq transform_make_vars($env_vars{$var});
}

# `export A B` / `unexport A B`; the names may come from variables
sub note_exports {
    my ($on, $names) = @_;
    $names = expand_vars($names) if $names =~ /\$/;
    $exported_vars{$_} = $on for grep { /^[A-Za-z_][A-Za-z0-9_]*$/ } split ' ', $names;
}

# Put the makefile's exported variables into %ENV, where recipe commands and
# sub-makes find them: the `export`ed ones, and those that came from the
# environment and were changed (make passes on its own value of them).
# GNU make expands them for every recipe line; here it is done once, when
# the makefile has been read.
sub apply_exports {
    our $in_parse;
    local $in_parse = 0;   # a $(shell) in an exported value is not the parse's
    my %undo;
    my %names = (%env_vars, %exported_vars);
    for my $name (sort keys %names) {
        my $export = $exported_vars{$name};
        if (defined $export && !$export) {
            $undo{$name} = delete $ENV{$name} if exists $ENV{$name};
            next;
        }
        next unless $export || !is_env_value($name);
        my $internal = $cmd_vars{$name} // $MV{$name};
        next unless defined $internal;
        my $value = unescape_dollars(expand_vars(format_output($internal)));
        next if defined $ENV{$name} && $ENV{$name} eq $value;
        $undo{$name} = $ENV{$name};
        $ENV{$name} = $value;
    }
    if (%undo) {
        # The names changed here and further up: under a job server the
        # recipes run elsewhere, and relay_to_job_server sends these along.
        my %changed = map { $_ => 1 } split(' ', $ENV{SMAK_EXPORTS} // ''), keys %undo;
        $undo{SMAK_EXPORTS} = $ENV{SMAK_EXPORTS};
        $ENV{SMAK_EXPORTS} = join(' ', sort keys %changed);
    }
    @exports_undo = %undo ? ($$, \%undo) : ();
}

# Set (or, for undef, remove) environment variables: a relayed job's
sub set_job_env {
    my ($env) = @_;
    for my $name (keys %{$env || {}}) {
        if (defined $env->{$name}) { $ENV{$name} = $env->{$name}; }
        else { delete $ENV{$name}; }
    }
}

# Take the last apply_exports back before a makefile is read again in the
# same process. A forked sub-make keeps them: they are its environment.
sub undo_exports {
    my ($pid, $undo) = splice(@exports_undo);
    return unless $undo && $pid == $$;
    for my $name (keys %$undo) {
        if (defined $undo->{$name}) { $ENV{$name} = $undo->{$name}; }
        else { delete $ENV{$name}; }
    }
}

# The value of a reference kept as $MV{REF}: a variable's, or what
# expand_vars makes of $(REF) when REF is not a variable name, such as the
# substitution reference $(SRCS:.c=.o).
sub mv_ref_value {
    my ($ref, $use_cmd_vars) = @_;
    my $val = $use_cmd_vars ? $cmd_vars{$ref} // $MV{$ref} : $MV{$ref};
    return $val if defined $val;
    return '' if $ref =~ /^[\w.-]+$/;
    return expand_vars("\$($ref)");
}

sub tee_print {
    my ($msg) = @_;
    print STDOUT $msg;
    print $log_fh $msg if $report_mode && $log_fh;
}

# Declared in .PHONY (in the makefile being read)
sub is_declared_phony {
    my ($target) = @_;
    for my $key (grep { /\t\.PHONY$/ } keys %pseudo_deps) {
        return 1 if grep { $_ eq $target } map { split ' ', expand_dep_text($_) } @{$pseudo_deps{$key} || []};
    }
    return 0;
}

# .SILENT: with no prerequisites silences every recipe, with prerequisites
# those targets' recipes (lz4: `$(V)$(VERBOSE).SILENT:`).
sub is_silent_target {
    my ($target) = @_;
    for my $key (grep { /\t\.SILENT$/ } keys %pseudo_deps) {
        my @t = map { split ' ', expand_dep_text($_) } @{$pseudo_deps{$key} || []};
        return 1 if !@t || grep { $_ eq $target } @t;
    }
    return 0;
}

# ifdef/ifndef and `?=`: the variable has a non-empty value, counting
# command-line variables (`$(MAKE) $@ BUILD_DIR=obj/..` in zstd re-reads the
# makefile expecting `ifndef BUILD_DIR` to be false).
sub var_has_value {
    my ($var) = @_;
    return 1 if defined $cmd_vars{$var} && $cmd_vars{$var} ne '';
    return exists $MV{$var} && defined $MV{$var} && $MV{$var} ne '';
}

# A missing explicit target with no prerequisites, no recipe and no
# pattern rule (zstd: `$(DEPFILES):` for its .d files) counts as updated;
# nothing produces it, so a relay must not submit it as a dependency.
sub is_empty_explicit_target {
    my ($t) = @_;
    my $key = "$makefile\t$t";
    return 0 unless exists $fixed_deps{$key};
    return 0 if @{$fixed_deps{$key} || []};
    return 0 if ($fixed_rule{$key} // '') =~ /\S/;
    return 0 if find_matching_patterns($t);
    return 1;
}

# smak's extension: conventional phony names (all, clean, test, ...) are
# phony without a .PHONY declaration, so a test/ or install/ directory does
# not hide them. Not when a regular file of that name exists: then it is the
# target's product, as in make (lua's `all: $(ALL_T) ; touch all`).
sub is_conventional_phony {
    my ($target) = @_;
    return 0 unless defined $target
        && $target =~ /^(clean|distclean|mostlyclean|maintainer-clean|realclean|clobber|install|uninstall|check|test|tests|all|help|info|dvi|pdf|ps|dist|tags|ctags|etags|TAGS)$/;
    return !-f $target;
}

# Relay mode: this smak runs under another smak's job server
# (SMAK_JOB_SERVER). Capture the targets' commands with a dry run and submit
# them to that server as jobs, then wait for them. Returns the exit code, or
# undef when the server cannot be reached (the caller builds by itself).
# Used by smak.pl and by the forked in-process sub-make of a -j build.
sub relay_to_job_server {
    my @targets = @_;
    my %goal = map { $_ => 1 } @targets;   # goals are never intermediate
    require IO::Socket::INET;
    require File::Spec;

    my ($host, $port) = split(/:/, $ENV{SMAK_JOB_SERVER});
    warn "Child smak connecting to parent job-server at $host:$port\n" if $ENV{SMAK_DEBUG};

    my $sock = IO::Socket::INET->new(
        PeerHost => $host,
        PeerPort => $port,
        Proto    => 'tcp',
        Timeout  => 10,
    );
    if (!$sock) {
        # Connection failed - fall back to sequential build
        warn "smak: Cannot connect to parent job-server at $host:$port: $! (falling back to sequential)\n" if $ENV{SMAK_DEBUG};
        return undef;
    }
    $sock->autoflush(1);

    # Identify as child smak
    print $sock "CHILD_CONNECT\n";
    $sock->flush();
    my $ready = <$sock>;
    chomp $ready if defined $ready;
    unless (defined $ready && $ready eq 'CHILD_READY') {
        warn "smak: Expected CHILD_READY from job-server, got: " . ($ready // 'EOF') . " (falling back to sequential)\n" if $ENV{SMAK_DEBUG};
        close($sock);
        return undef;
    }
    warn "Child smak connected, got CHILD_READY\n" if $ENV{SMAK_DEBUG};
    # the job-master prints the second once this sub-make's jobs are done
    print $sock "CHILD_OUTPUT $dir_msgs[0]\nCHILD_LAST_OUTPUT $dir_msgs[1]\n" if @dir_msgs;

    # The jobs run in the job-master's workers, not in this process: send
    # the variables exported here and by the makes above (apply_exports),
    # and the command-line variables, for their environment.
    for my $name (split(' ', $ENV{SMAK_EXPORTS} // ''), 'SMAK_EXPORTS', 'MAKEFLAGS') {
        next unless $name =~ /^\w+$/;
        if (exists $ENV{$name}) {
            (my $value = $ENV{$name}) =~ s/\n/ /g;
            print $sock "CHILD_ENV $name=$value\n";
        } else {
            print $sock "CHILD_ENV $name\n";
        }
    }

    # Dry-run capture of targets at this level only
    # ($relay_capture_mode prevents fork-expand of recursive makes -
    #  those will be executed by workers, spawning further child relays)
    use Cwd 'getcwd';
    my $cwd = getcwd();
    {
        local $dry_run_mode = 1;
        local $capture_targets = {};
        local $relay_capture_mode = 1;

        # Suppress stdout during dry-run capture
        open(my $save_stdout, '>&', \*STDOUT);
        open(STDOUT, '>', '/dev/null');

        my @targets_to_build = @targets ? @targets : (get_default_target() || 'all');
        for my $target (@targets_to_build) {
            eval { build_target($target, {}, 0); };
            warn "Child smak: build_target('$target') failed: $@\n" if $@ && $ENV{SMAK_DEBUG};
        }

        open(STDOUT, '>&', $save_stdout);

        # A prerequisite that leads back to its own target is dropped, as make
        # does ("Circular a <- b dependency dropped."): the job-master would
        # hold each of the two jobs for the other.  Walked as make walks: from
        # the goals, a target's prerequisites in the order written, those
        # after the `|` last; the one dropped is the one that closes the ring.
        my %cycle_edge;   # "target\tprerequisite" => 1
        {
            my %state;    # 1: on the path being walked, 2: done
            my $all = sub { my $ci = $capture_targets->{$_[0]};
                            [@{$ci->{deps} || []}, @{$ci->{order_only} || []}] };
            for my $goal (@targets_to_build, sort keys %{$capture_targets}) {
                next if $state{$goal} || !$capture_targets->{$goal};
                $state{$goal} = 1;
                my @path = ([$goal, $all->($goal)]);
                while (@path) {
                    my ($node, $todo) = @{$path[-1]};
                    unless (@$todo) { $state{$node} = 2; pop @path; next; }
                    my $pre = shift @$todo;
                    if (($state{$pre} // 0) == 1) {
                        warn "$MKP: Circular $node <- $pre dependency dropped.\n"
                            unless $cycle_edge{"$node\t$pre"}++;
                        next;
                    }
                    next if $state{$pre} || !$capture_targets->{$pre};
                    $state{$pre} = 1;
                    push @path, [$pre, $all->($pre)];
                }
            }
        }
        # a captured target's prerequisites of one kind, without those dropped
        my $prereqs = sub {
            my ($name, $kind) = @_;
            grep { !$cycle_edge{"$name\t$_"} } @{$capture_targets->{$name}{$kind} || []};
        };
        my $has_recipe = sub { (($_[0]{expanded_rule} || $_[0]{rule} || '') =~ /\S/) ? 1 : 0 };

        # Submit each captured target with a command to the parent job-server
        # Track multi-output sibling groups so we only submit once per group
        my %submitted_sibling_group;
        my $job_count = 0;
        for my $target (keys %{$capture_targets}) {
            my $info = $capture_targets->{$target};
            my $rule = $info->{expanded_rule} || $info->{rule} || '';
            next unless $rule =~ /\S/;  # Skip no-command targets
            my $exec_dir = $info->{exec_dir} || $cwd;

            # Check for multi-output siblings - only submit once per group
            my @siblings = @{$info->{siblings} || []};
            if (@siblings > 1) {
                my $group_key = join('&', sort @siblings);
                if ($submitted_sibling_group{$group_key}++) {
                    warn "Child smak skipping sibling: $target (already submitted via group $group_key)\n" if $ENV{SMAK_DEBUG};
                    next;
                }
            }

            my @deps = $prereqs->($target, 'deps');
            my @direct_deps = @deps;
            # Recipe-less targets are not submitted (zstd: `lib: libzstd.a
            # libzstd`, needed by lib-release): depend on what they depend on,
            # or the job-server waits for a job that never comes.
            my %seen_composite;
            my $flatten;
            $flatten = sub {
                map {
                    my $ci = $capture_targets->{$_};
                    ($ci && !((($ci->{expanded_rule} || $ci->{rule} || '') =~ /\S/))
                        && @{$ci->{deps} || []} && !-e $_ && !$seen_composite{$_}++)
                        ? $flatten->($prereqs->($_, 'deps')) : ($_)
                } @_;
            };
            @deps = $flatten->(@deps);
            # Order-only prerequisites this sub-make has a job for (nvc's
            # `lib/std/X: x.vhd | bin/nvc`): the job waits for them, whether
            # or not their file exists (an out-of-date bin/nvc relinks first;
            # the job server decides whether that job runs).  A recipe-less
            # one stands for everything it depends on, order-only or not.  One
            # with no job here (exists, only .PHONY, or no rule) is not sent:
            # nothing would ever make it and the job would wait forever.
            my %seen_order_only;
            my $order_only_jobs;
            $order_only_jobs = sub {
                map {
                    my $ci = $capture_targets->{$_};
                    (!$ci || $seen_order_only{$_}++) ? ()
                        : $has_recipe->($ci) ? ($_)
                        : $order_only_jobs->($prereqs->($_, 'deps'), $prereqs->($_, 'order_only'))
                } @_;
            };
            # Its own, and those of the recipe-less targets among its normal
            # prerequisites (`out: tools`, `tools: | bin/tool`): no job is
            # sent for `tools`, so nothing else would wait for bin/tool.
            my @order_only_names = $prereqs->($target, 'order_only');
            my %seen_recipe_less;
            my $through_recipe_less;
            $through_recipe_less = sub {
                for my $d (@_) {
                    my $ci = $capture_targets->{$d};
                    next if !$ci || $has_recipe->($ci) || $seen_recipe_less{$d}++;
                    push @order_only_names, $prereqs->($d, 'order_only');
                    $through_recipe_less->($prereqs->($d, 'deps'));
                }
            };
            $through_recipe_less->(@direct_deps);
            my @order_only = grep { $_ ne $target } $order_only_jobs->(@order_only_names);
            # A missing prerequisite with no rule body (`FORCE:`) is not sent:
            # no job would make it. As in make, it makes this target's recipe
            # run every time; what depends on the target is then judged by
            # its time (bugs.md: FORCE dropped in a sub-make under -j).
            my $forced = grep { !-e $_ && is_empty_explicit_target($_) } @deps;
            @deps = grep { -e $_ || !is_empty_explicit_target($_) } @deps;
            my $silent_target = is_silent_target($target);  # .SILENT: here
            my $phony_target = is_declared_phony($target);
            # made here only through an implicit rule chain: the job-master
            # deletes it at the end, as this sub-make would
            my $intermediate = !$goal{$target} && !-e $target && is_intermediate_candidate($target);

            # Re-express target/deps/siblings relative to exec_dir. Capture keys
            # are relative to THIS child's cwd, but the job-server forms a job's
            # path as exec_dir/target. At >=2 levels of nested recursive-make the
            # key carries a sub-make dir prefix that exec_dir already contains
            # (e.g. target=src/util.o, exec_dir=.../lib/src) -> the server would
            # build .../lib/src/src/util.o, whose dep never appears -> the job is
            # deferred forever -> hang. abs2rel against exec_dir collapses that
            # and is a no-op for the already-correct single-level case.
            {
                my $abs_exec = File::Spec->file_name_is_absolute($exec_dir)
                             ? $exec_dir : File::Spec->rel2abs($exec_dir, $cwd);
                my $rerel = sub {
                    my ($p) = @_;
                    return $p if File::Spec->file_name_is_absolute($p);
                    return File::Spec->abs2rel(File::Spec->rel2abs($p, $cwd), $abs_exec);
                };
                $target   = $rerel->($target);
                @deps     = map { $rerel->($_) } @deps;
                @order_only = map { $rerel->($_) } @order_only;
                @siblings = map { $rerel->($_) } @siblings;
            }
            warn "Child smak submitting: $target (exec_dir=$exec_dir, deps=" . scalar(@deps) . ", siblings=" . scalar(@siblings) . ")\n" if $ENV{SMAK_DEBUG};
            # Use line-count protocol for multi-line commands
            my @cmd_lines = grep { /\S/ } split(/\n/, $rule);
            @cmd_lines = map { /^\s*[+-]*@/ ? $_ : "\@$_" } @cmd_lines if $silent_target;
            # What the target changes in its recipe's environment
            # (`debug: export CFLAGS = -g`).  The job runs in a worker of the
            # job-master, which knows this sub-make's environment (CHILD_ENV)
            # and nothing of its targets'.  Sent before the job, where a
            # job-master that does not know the line skips it.
            if (my $job_env = $info->{env}) {
                for my $name (sort keys %$job_env) {
                    next unless $name =~ /^\w+$/;
                    if (defined $job_env->{$name}) {
                        (my $value = $job_env->{$name}) =~ s/\n/ /g;
                        print $sock "CHILD_JOB_ENV $name=$value\n";
                    } else {
                        print $sock "CHILD_JOB_ENV $name\n";
                    }
                }
            }
            print $sock "SUBMIT_JOB\n";
            print $sock "$target\n";
            print $sock "$exec_dir\n";
            print $sock "DEPS " . scalar(@deps) . "\n";
            for my $dep (@deps) {
                print $sock "$dep\n";
            }
            # Send siblings (other targets produced by this same command)
            my @other_siblings = grep { $_ ne $target } @siblings;
            print $sock "SIBLINGS " . scalar(@other_siblings) . "\n";
            for my $sib (@other_siblings) {
                print $sock "$sib\n";
            }
            # .PHONY in this makefile: always run (zstd's libzstd.a re-runs
            # `$(MAKE) $@ BUILD_DIR=..`; judged by its file it was skipped
            # and a touched source was never recompiled)
            print $sock "PHONY\n" if $phony_target;
            print $sock "ORDER_ONLY $_\n" for @order_only;
            print $sock "INTERMEDIATE\n" if $intermediate;
            print $sock "ALWAYS\n" if $forced && !$phony_target;
            print $sock "COMMAND_LINES " . scalar(@cmd_lines) . "\n";
            for my $cmd_line (@cmd_lines) {
                print $sock "$cmd_line\n";
            }
            $sock->flush();
            $job_count++;
        }

        # Signal all jobs submitted
        print $sock "CHILD_DONE $job_count\n";
        $sock->flush();
        warn "Child smak submitted $job_count jobs, waiting for CHILD_COMPLETE\n" if $ENV{SMAK_DEBUG};
    }

    # Wait for completion from parent job-server
    my $exit_code = 1;  # Default to failure if no response
    while (my $response = <$sock>) {
        chomp $response;
        if ($response =~ /^CHILD_COMPLETE (\d+)$/) {
            $exit_code = $1;
            warn "Child smak got CHILD_COMPLETE $exit_code\n" if $ENV{SMAK_DEBUG};
            last;
        }
    }
    close($sock);
    return $exit_code;
}

sub classify_target {
    my ($target) = @_;
    if ($target =~ /^\./) {
        return 'pseudo';
    } elsif ($target =~ /%/) {
        return 'pattern';
    } else {
        return 'fixed';
    }
}

# Find all pattern rules matching a target, sorted by stem length (shortest first).
# GNU make uses shortest-stem as the tie-breaker when multiple pattern rules match.
# Returns list of [$pkey, $stem] arrayrefs, or empty list if no match.
# Pattern rules in use by the targets being made further up the current
# chain: make never uses a rule twice in one chain (jemalloc's
# `test/unit/%: test/unit/%.o` with EXE empty matched its own prerequisite:
# a0.d -> a0.d.o -> a0.d.o.o ...)
our %active_pattern_chain;

# The recipe of the pattern rule just read (its prerequisites were pushed
# as the last variant of $key when the rule line was read). Keeps
# %pattern_rule aligned with %pattern_deps. As GNU make: a pattern rule with
# no recipe cancels the rule with the same target and prerequisites; one
# with a recipe replaces it.
sub store_pattern_recipe {
    my ($key, $recipe) = @_;
    my $d = $pattern_deps{$key} or return;
    return unless @$d;
    my $r = $pattern_rule{$key} //= [];
    my $o = $pattern_order_only{$key} //= [];
    my $m = $pattern_meta{$key} //= [];
    my $last = $#$d;
    my $sig = join("\0", @{$d->[$last] || []});
    for (my $i = $last - 1; $i >= 0; $i--) {
        next unless join("\0", @{$d->[$i] || []}) eq $sig;
        splice(@$_, $i, 1) for grep { @$_ > $i } $d, $r, $o, $m;
        $last--;
    }
    if (defined $recipe && $recipe ne '') {   # `%.x: ;` has an (empty) recipe
        $r->[$last] = $recipe;
    } else {
        $pattern_cancelled{"$key\t$sig"} = 1;
        splice(@$_, $last, 1) for grep { @$_ > $last } $d, $r, $o, $m;
    }
    $r->[$#$d] //= '' if @$d;   # no holes
    $#$r = $#$d;
}

# Files named as prerequisites of explicit rules (for the compatibility pass
# of implicit_search).
our ($_mentioned_sig, %_mentioned) = ('');
sub mentioned_as_prereq {
    my ($f) = @_;
    my $sig = scalar(keys %fixed_deps) . '/' . scalar(keys %pseudo_deps) . "/$makefile";
    if ($sig ne $_mentioned_sig) {
        %_mentioned = ();
        for my $h (\%fixed_deps, \%pseudo_deps) {
            $_mentioned{$_} = 1 for map { @{$_ || []} } values %$h;
        }
        $_mentioned_sig = $sig;
    }
    return $_mentioned{$f};
}

# The recipe of .DEFAULT: make uses it for a file that no rule makes
sub default_recipe {
    for my $h (\%fixed_rule, \%pseudo_rule) {
        my $r = $h->{"$makefile\t.DEFAULT"};
        return $r if defined $r && $r =~ /\S/;
    }
    return undef;
}

sub is_explicit_target {
    my ($f) = @_;
    my $k = "$makefile\t$f";
    return exists $fixed_deps{$k} || exists $fixed_rule{$k} || exists $pseudo_deps{$k};
}

# GNU make's implicit rule search (implicit.c pattern_search): which pattern
# rule makes $target. The rules that match are tried shortest stem first,
# then in the order they were defined; a match-anything rule (`%: ...`) only
# if no specific one matches, and never for a file a chain needs unless it
# is terminal (`%:: ...`). A rule applies if each prerequisite exists, ought
# to exist (is a target, or an explicit prerequisite of $target), is found
# through VPATH, or -- on a second pass, not for terminal rules -- can be
# made by such a rule in turn. Then, a pass where a prerequisite named on
# any explicit rule will do. Returns {pkey, variant, stem, deps} or undef.
sub implicit_search {
    my ($target, $explicit, $recursions, $compat, $in_use, $dir) = @_;
    $explicit ||= []; $recursions ||= 0; $in_use ||= {};
    use Cwd 'getcwd';
    $dir //= getcwd();
    my $exists = sub { my $f = shift; -e ($f =~ m{^/} ? $f : "$dir/$f") };
    return undef if $recursions > 8;
    my (@try, $specific);
    for my $pkey (keys %pattern_rule) {
        next unless $pkey =~ /^[^\t]+\t(.+)$/;
        my $pattern = $1;
        next unless $pattern =~ /%/;
        (my $re = quotemeta($pattern)) =~ s/\\%/(.*)/;
        next unless $target =~ /^$re$/s;
        my $stem = $1;
        my $anything = $pattern eq '%';
        my $rules = $pattern_rule{$pkey};
        my @rules = ref($rules) eq 'ARRAY' ? @$rules : ($rules);
        my $dl = $pattern_deps{$pkey} || [];
        my @dl = (@$dl && ref($dl->[0]) ne 'ARRAY') ? ($dl) : @$dl;
        for my $i (0 .. $#rules) {
            my ($seq, $term) = split ' ', ($pattern_meta{$pkey}[$i] // ''), 2;
            $seq = 1e9 + $i unless defined $seq && $seq ne '';   # built-in rules come last
            $term ||= 0;
            next if $recursions > 0 && $anything && !$term;
            $specific = 1 unless $anything;
            my @deps = @{$dl[$i] || []};
            if (grep { /^\x01SE\x01/ } @deps) {
                # .SECONDEXPANSION: % is the stem (first in each word), then
                # expand; the results are prerequisites as they are
                @deps = map {
                    if (/^\x01SE\x01(.*)$/s) {
                        my $t = join(' ', map { (my $w = $_) =~ s/%/$stem/; $w } split(/(\s+)/, $1));
                        my ($n) = se_expand_text($t, {'@' => $target, '*' => $stem,
                            '<' => $explicit->[0] // '', '+' => join(' ', @$explicit),
                            '^' => join(' ', do { my %u; grep { !$u{$_}++ } @$explicit }),
                            '|' => join(' ', @{$fixed_order_only{"$makefile\t$target"} || []})});
                        map { "\x01=$_" } @$n;
                    } else { $_ }
                } @deps;
            }
            next if !@deps && ($rules[$i] // '') eq '';
            next if $in_use->{"$pkey\t$i"};
            push @try, {pkey => $pkey, variant => $i, stem => $stem, deps => \@deps,
                        seq => $seq, term => $term, anything => $anything};
        }
    }
    return undef unless @try;
    @try = sort { length($a->{stem}) <=> length($b->{stem}) || $a->{seq} <=> $b->{seq} } @try;
    @try = grep { $_->{term} || !$_->{anything} } @try if $specific;
    my %expl = map { $_ => 1 } @$explicit;
    my $found_compat = 0;
    for my $intermed (0, 1) {
        RULE: for my $t (@try) {
            next if $intermed && $t->{term};
            my @out;
            for my $dep (@{$t->{deps}}) {
                my $d = $dep;
                $d =~ s/%/$t->{stem}/ unless $d =~ s/^\x01=//;
                if ($d =~ /\$/) {   # $(srcdir)/%.c
                    $d = expand_vars($d);
                    $d =~ s/\$MV\{([^}]+)\}/$MV{$1} \/\/ ''/ge;
                }
                push @out, $d;
                next if $expl{$d} || is_explicit_target($d);
                next if $exists->($d);
                if (mentioned_as_prereq($d)) {
                    next if $compat;
                    $found_compat = 1;
                }
                my $v = resolve_vpath($d, $dir);
                next if defined $v && $v ne $d && $exists->($v);
                if ($intermed) {
                    local $in_use->{"$t->{pkey}\t$t->{variant}"} = 1;
                    next if implicit_search($d, [], $recursions + 1, $compat, $in_use, $dir);
                }
                next RULE;
            }
            return {pkey => $t->{pkey}, variant => $t->{variant}, stem => $t->{stem}, deps => \@out};
        }
    }
    return implicit_search($target, $explicit, $recursions, 1, $in_use, $dir)
        if $found_compat && !$compat && $recursions == 0;
    return undef;
}

# A number argument of a make function, as make checks it: blanks around
# it, an optional sign, digits; else make stops with WHAT and the value.
sub make_file_function {
    my ($op, @text) = @_;
    my $stop = sub { die make_message("*** $_[0].  Stop.") . "\n" };
    if ($op =~ /^(>>?)\s*(\S*)/) {
        my ($mode, $nm) = ($1, $2);
        $stop->("file: missing filename") if $nm eq '';
        open(my $fh, $mode, $nm) or $stop->("open: $nm: $!");
        if (@text) {
            my $t = unescape_dollars($text[0]);
            print $fh $t;
            print $fh "\n" if $t eq '' || $t !~ /\n\z/;
        }
        close($fh) or $stop->("close: $nm: $!");
        return '';
    } elsif ($op =~ /^<\s*(\S*)/) {
        my $nm = $1;
        $stop->("file: missing filename") if $nm eq '';
        $stop->("file: too many arguments") if @text;
        open(my $fh, '<', $nm) or do {
            return '' if $!{ENOENT};
            $stop->("open: $nm: $!");
        };
        local $/;
        my $c = <$fh> // '';
        close($fh);
        $c =~ s/\r?\n\z//;
        $c =~ s/\$/\$\$/g;   # file text is not expanded again
        return $c;
    }
    $op =~ s/^\s+//;
    $stop->("file: invalid file operation: $op");
}

# .SECONDEXPANSION: the kept prerequisite text of explicit rules is
# expanded again, now that the makefile is read: with the target's own
# variables, and $@, $<, $^, $+, $|, $* from the rules before it.
# Expand second-expansion text: automatic variables from %$av, then the
# makefile's variables and functions. Returns ([prereqs], [order-only]).
sub se_expand_text {
    my ($t, $av) = @_;
    $t =~ s/\x00DOLLAR\x00([\@<^+|*])/$av->{$1} \/\/ ''/ge;
    $t =~ s/\x00DOLLAR\x00\(([\@<^+|*])\)/$av->{$1} \/\/ ''/ge;
    $t =~ s/\x00DOLLAR\x00\x00DOLLAR\x00/\x00KEEP\x00/g;
    $t =~ s/\x00DOLLAR\x00([^({])/\$($1)/g;   # $b is $(b): one-letter name
    $t =~ s/\x00DOLLAR\x00/\$/g;
    $t =~ s/\x00KEEP\x00/\x00DOLLAR\x00/g;
    $t = transform_make_vars($t);
    while ($t =~ /\$MV\{([^}]+)\}/) {
        my $var = $1;
        my $val = mv_ref_value($var, 1);
        $t =~ s/\$MV\{\Q$var\E\}/$val/;
    }
    $t = expand_vars($t) if $t =~ /\$[({]/;
    my ($normal, $order) = ($t, '');
    my $bar = toplevel_index($t, '|');
    ($normal, $order) = (substr($t, 0, $bar), substr($t, $bar + 1)) if defined $bar;
    my @n = glob_prereqs(grep { $_ ne '' } split_make_words($normal));
    my @o = glob_prereqs(grep { $_ ne '' } split_make_words($order));
    s/\x00DOLLAR\x00/\$/g for @n, @o;
    return (\@n, \@o);
}

sub apply_second_expansion {
    for my $key (@se_key_order) {
        my $list = $fixed_deps{$key} or next;
        next unless grep { /^\x01SE\x01/ } @$list;
        my (undef, $target) = split /\t/, $key, 2;
        my (@new, @oo);
        @oo = @{$fixed_order_only{$key} || []};
        my $saved = apply_target_specific_vars($target);
        for my $d (@$list) {
            if ($d !~ /^\x01SE\x01(.*)$/s) { push @new, $d; next }
            my $t = $1;
            my ($n, $o) = se_expand_text($t, {'@' => $target, '<' => $new[0] // '',
                      '^' => join(' ', do { my %u; grep { !$u{$_}++ } @new }),
                      '+' => join(' ', @new),
                      '|' => join(' ', do { my %u; grep { !$u{$_}++ } @oo }),
                      '*' => $static_stem{$key} // ''});
            my @n = @$n; my @o = @$o;
            push @new, @n;
            push @oo, @o;
        }
        restore_target_specific_vars($saved);
        $fixed_deps{$key} = \@new;
        $fixed_order_only{$key} = \@oo if @oo;
    }
}

sub make_numeric {
    my ($v, $what) = @_;
    my $bad = $v =~ /^\s*$/ ? 'empty value'
            : $v !~ /^\s*[-+]?\d+\s*$/ ? "'$v'" : undef;
    if (!defined $bad) {
        (my $n = $v) =~ s/^\s+|\s+$//g;
        $n =~ s/^\+//;
        return $n + 0 if length($n =~ s/^-//r) < 19 || ($n =~ s/^-//r) le '9223372036854775807' && length($n =~ s/^-//r) == 19;
        $bad = "'$v' out of range";
    }
    die make_message("*** $what: $bad.  Stop.") . "\n";
}

sub find_matching_patterns {
    my ($target) = @_;
    my @matches;
    for my $pkey (keys %pattern_rule) {
        next if $active_pattern_chain{$pkey};
        if ($pkey =~ /^[^\t]+\t(.+)$/) {
            my $pattern = $1;
            my $pattern_re = quotemeta($pattern);
            $pattern_re =~ s/\\%/(.*)/g;
            if ($target =~ /^$pattern_re$/) {
                push @matches, [$pkey, $1];
            }
        }
    }
    # Sort by stem length (shortest first) - GNU make tie-breaking rule
    @matches = sort { length($a->[1]) <=> length($b->[1]) } @matches;
    return @matches;
}

# Can this explicitly requested goal be made at all?  GNU make stops with
# "No rule to make target 'X'.  Stop." (exit 2) when a command-line goal has
# no explicit rule, no matching pattern/suffix/built-in implicit rule, and
# does not exist as a file.  smak's job path deliberately assumes such names
# exist when they appear as *dependencies* (source files, .git metadata), so
# the check has to happen at the goal level.  Conservative: any plausible way
# to build the target returns true; only a definitely unmakeable goal fails.
sub goal_has_rule {
    my ($target) = @_;
    return 1 if -e $target;
    return 1 if defined default_recipe();
    my $key = "$makefile\t$target";
    for my $h (\%fixed_deps, \%fixed_rule, \%pseudo_deps, \%pseudo_rule) {
        return 1 if exists $h->{$key};
    }
    # Rule keys may carry unexpanded variables (e.g. prog$(EXEEXT)).
    for my $h (\%fixed_deps, \%pseudo_deps) {
        for my $stored_key (keys %$h) {
            next unless $stored_key =~ /^\Q$makefile\E\t(.+)$/;
            my $expanded = transform_make_vars($1);
            while ($expanded =~ /\$MV\{([^}]+)\}/) {
                my $var = $1;
                my $val = $MV{$var} // '';
                $expanded =~ s/\$MV\{\Q$var\E\}/$val/;
            }
            return 1 if $expanded eq $target;
        }
    }
    return 1 if implicit_search($target);
    return 1 if can_build_from_suffix_rule($target, $makefile);
    # Built-in implicit rules: X.o from X.{c,cc,cpp,C,cxx,c++}; X from X.c etc.
    my $base = $target =~ /^(.+)\.o$/ ? $1 : $target;
    for my $ext ('c', 'cc', 'cpp', 'C', 'cxx', 'c++') {
        return 1 if -f "$base.$ext";
    }
    # VPATH may supply the file.
    use Cwd 'getcwd';
    my $resolved = eval { resolve_vpath($target, getcwd()) };
    return 1 if defined $resolved && $resolved ne $target && -e $resolved;
    return 0;
}

# The right-hand side of `target: [export|override|private]... VAR op value`
# as {var, op, value, export, override, private}, or undef when it is a
# prerequisite list.
sub parse_target_var {
    my ($rhs) = @_;
    my %mod;
    while ($rhs =~ s/^(export|unexport|override|private)\s+(?=\S)//) {
        my $kw = $1;
        # `export` alone, or `export = x`, is an ordinary name
        if ($rhs !~ /^[A-Za-z_.][\w.-]*\s*(?:[:?+!]|::|:::)?=/) { $rhs = "$kw $rhs"; last; }
        $mod{$kw} = 1;
    }
    return undef unless $rhs =~ /^([A-Za-z_.][\w.-]*)\s*(:::=|::=|[:?+!]?=)\s*(.*)$/;
    my ($var, $op, $value) = ($1, $2, $3);
    $op = ':=' if $op eq '::=';
    if ($op eq '!=') {
        # `VAR != cmd`: the command runs when the line is read
        $value = transform_make_vars(run_make_shell(unescape_dollars(expand_vars(format_output($value)))));
        $op = '=';
    }
    return { var => $var, op => $op, value => $value, %mod };
}

our %tsv_active;  # targets whose target-specific values are in %MV now

# The environment a recipe runs with, where it differs from %ENV: under
# target-specific values an exported variable (and one exported only for the
# target, `target: export VAR = v`) has the target's value, as GNU make
# expands exported variables for each recipe. undef when nothing differs.
sub recipe_env {
    return undef unless %tsv_active;
    our $in_parse;
    local $in_parse = 0;
    my %env;
    my %names = (%env_vars, %exported_vars);
    for my $name (sort keys %names) {
        my $export = $exported_vars{$name};
        if (defined $export && !$export) {   # unexported: not in the recipe's environment
            $env{$name} = undef if exists $ENV{$name};
            next;
        }
        next unless $export || !is_env_value($name);
        my $internal = $cmd_vars{$name} // $MV{$name};
        my $value = defined $internal ? unescape_dollars(expand_vars(format_output($internal))) : undef;
        next if !defined $value && !exists $ENV{$name};
        next if defined $value && defined $ENV{$name} && $ENV{$name} eq $value;
        $env{$name} = $value;
    }
    return undef unless %env;
    # A sub-make in the recipe passes these on to the job-server's workers
    # with its own jobs (connect_to_job_server: CHILD_ENV)
    my %all = map { $_ => 1 } split(' ', $ENV{SMAK_EXPORTS} // ''), keys %env;
    $env{SMAK_EXPORTS} = join(' ', sort keys %all);
    return \%env;
}

# Apply target-specific variables to %MV in an ephemeral context.
# Returns a hashref of saved original values (pass to restore_target_specific_vars).
# GNU make propagates target-specific variables to prerequisites, so this should
# be called before building dependencies and restored after rule execution.
sub apply_target_specific_vars {
    my ($target) = @_;
    my %saved;
    my $key = "$makefile\t$target";
    # Pattern-specific values (`%-release : DEBUGFLAGS :=`, zstd) come
    # first, then the target's own, as in GNU make.
    # Several patterns: longer stems first, so the more specific one wins;
    # then in the order they were defined.
    my (@mods, @pm);
    for my $pkey (grep { /%/ } keys %target_specific_vars) {
        my ($mf, $pat) = split /\t/, $pkey, 2;
        next unless $mf eq $makefile && defined $pat;
        my $re = join('(.*)', map { quotemeta } split(/%/, $pat, 2));
        next unless $target =~ /^$re$/s;
        my $len = length($1 // '');
        push @pm, map { [$len, $_->{seq} // 0, $_] } @{$target_specific_vars{$pkey}};
    }
    push @mods, map { $_->[2] } sort { $b->[0] <=> $a->[0] || $a->[1] <=> $b->[1] } @pm;
    push @mods, @{$target_specific_vars{$key}} if exists $target_specific_vars{$key};
    return \%saved unless @mods;
    # Already in effect (the queue and the recipe path both apply them, and
    # a target can be reached again below itself): `+=` must not stack.
    return \%saved if $tsv_active{$key};
    $tsv_active{$key} = 1;
    $saved{"\0active"} = $key;
    for my $mod (@mods) {
        my ($var, $op, $value) = @{$mod}{qw(var op value)};
        # Only save the original value once per variable (first modification wins)
        $saved{$var} = exists $MV{$var} ? $MV{$var} : undef unless exists $saved{$var};
        if ($mod->{export} || $mod->{unexport}) {
            $saved{"\0export"}{$var} = $exported_vars{$var} unless exists $saved{"\0export"}{$var};
            $exported_vars{$var} = $mod->{export} ? 1 : 0;
        }
        # A command-line value wins over the makefile's unless `override`
        next if exists $cmd_vars{$var} && !$mod->{override};
        if ($mod->{override} && exists $cmd_vars{$var}) {
            $saved{"\0cmd"}{$var} = $cmd_vars{$var} unless exists $saved{"\0cmd"}{$var};
            delete $cmd_vars{$var};
        }
        if ($op eq '+=') {
            if (exists $MV{$var} && $MV{$var} ne '') {
                $MV{$var} .= " $value";
            } else {
                $MV{$var} = $value;
            }
        } elsif ($op eq ':=') {
            my $make_syntax = format_output($value);
            my $expanded = expand_vars($make_syntax);
            $MV{$var} = transform_make_vars($expanded);
        } elsif ($op eq '?=') {
            unless (var_has_value($var)) {
                $MV{$var} = $value;
            }
        } else {
            # = operator (simple/lazy assignment)
            $MV{$var} = $value;
        }
        warn "DEBUG: Applied target-specific var for '$target': $var $op (now: " . substr($MV{$var} // '', 0, 80) . ")\n" if $ENV{SMAK_DEBUG};
    }
    return \%saved;
}

# Restore %MV from saved values after target-specific variable context
sub restore_target_specific_vars {
    my ($saved) = @_;
    delete $tsv_active{$saved->{"\0active"}} if defined $saved->{"\0active"};
    for my $var (keys %{$saved->{"\0export"} || {}}) {
        my $was = $saved->{"\0export"}{$var};
        if (defined $was) { $exported_vars{$var} = $was; } else { delete $exported_vars{$var}; }
    }
    $cmd_vars{$_} = $saved->{"\0cmd"}{$_} for keys %{$saved->{"\0cmd"} || {}};
    for my $var (grep { !/^\0/ } keys %$saved) {
        if (defined $saved->{$var}) {
            $MV{$var} = $saved->{$var};
        } else {
            delete $MV{$var};
        }
    }
}

# The same for a job the job-master ran: its target as the makefile names it
# (relative to the directory the recipe ran in), with the place of the
# recipe's last line
sub job_err_target {
    my ($job) = @_;
    my $shown = $job->{target};
    $shown =~ s{^\Q$job->{exec_dir}\E/}{} if $job->{exec_dir} && $job->{exec_dir} ne '.';
    my $locs = $job->{locs};
    return ($locs && @$locs) ? "$locs->[-1]: $shown" : $shown;
}

# The target part of make's "*** [FILE:LINE: target] Error N"
sub err_target {
    my ($target) = @_;
    return defined $recipe_loc ? "$recipe_loc: $target" : $target;
}

# The character that starts a recipe line (.RECIPEPREFIX, default tab);
# undef for the default
sub recipe_prefix {
    my $rp = $MV{'.RECIPEPREFIX'};
    return undef unless defined $rp;
    $rp = expand_vars(format_output($rp));
    return $rp eq '' ? undef : substr($rp, 0, 1);
}

# make's errors for a malformed ifeq/ifneq line
sub check_conditional_syntax {
    my ($line) = @_;
    return unless $line =~ /^\s*(?:else\s+)?(ifn?eq)\b(.*)$/;
    my ($kw, $rest) = ($1, $2);
    die make_message("*** missing separator (ifeq/ifneq must be followed by whitespace).  Stop.") . "\n"
        if $rest =~ /^\(/;
    (my $args = $rest) =~ s/\s+#.*$//;
    die make_message("*** invalid syntax in conditional.  Stop.") . "\n"
        if $args !~ /\S/ || !(my @a = parse_ifeq_args($args));
}

# make's "missing separator" for a line that is not make syntax and does not
# expand to nothing. Lines with ':' or '=' are left alone (smak may not know
# every form make accepts), as are directives.
sub check_missing_separator {
    my ($line, $in_rule, $raw) = @_;   # $raw: the first physical line as written
    return if $line !~ /\S/ || $line =~ /^\s*#/ || $line =~ /[:=]/;
    return if $line =~ /^\t/;
    return if $line =~ /^\s*(?:undefine|override|private|define|endef|load|-?s?include|vpath|export|unexport|else|endif|ifn?def|ifn?eq)\b/;
    my $text = expand_vars(format_output(transform_make_vars($line)));
    $text =~ s/\x00DOLLAR\x00/\$/g;
    return if $text !~ /\S/;
    my $hint = ($in_rule && ($raw // $line) =~ /^ {8}/ && !defined recipe_prefix())
        ? ' (did you mean TAB instead of 8 spaces?)' : '';
    die make_message("*** missing separator$hint.  Stop.") . "\n";
}

# A message as make words it: "FILE:LINE: text" while a makefile is read or
# a recipe line is expanded, "smak: text" otherwise.
sub make_message {
    my ($text) = @_;
    our $in_parse;
    return "$parse_file:$parse_line: $text" if $in_parse && defined $parse_file && $parse_line;
    return "$recipe_loc: $text" if defined $recipe_loc;
    return "$MKP: $text";
}

# $(shell cmd) as make runs it: output with newlines turned into spaces and
# the trailing one dropped; a failed command yields "".
our @parse_shell_log;   # [cmd, output] of each $(shell) run while parsing
our $in_parse = 0;
sub run_make_shell {
    my ($cmd) = @_;
    # /bin/sh explicitly: Perl runs a string without the metacharacters it
    # knows directly, and `#` (a shell comment) is not one of them
    my $out = '';
    if (open(my $fh, '-|', '/bin/sh', '-c', $cmd)) {
        local $/;
        $out = <$fh> // '';
        close($fh);
    }
    $out =~ s/\r?\n\z//;
    $out =~ s/\r?\n/ /g;
    return $out;
}

sub expand_vars {
    my ($text, $depth) = @_;
    $depth ||= 0;
    return $text if $depth > 10;  # Prevent infinite recursion

    # Convert shell-style ${VAR} to make-style $(VAR) for uniform handling
    # This handles autoconf-generated Makefiles that use ${prefix}, ${exec_prefix}, etc.
    $text =~ s/\$\{(\w+)\}/\$($1)/g;

    # Substitute automatic variables ($@, $<, $^, $*) if set via recipe context.
    # This must happen before AND inside the expansion loop so that:
    # - Direct $@ in the text gets resolved (before the loop)
    # - $@ appearing from variable expansion gets resolved (inside the loop)
    # - Recursive calls for function args also resolve $@ (before the loop)
    if (%auto_vars) {
        for my $var (keys %auto_vars) {
            $text =~ s/\$\Q$var\E/$auto_vars{$var}/g;
        }
    }

    # Prevent infinite loops from unsupported functions
    # Note: Large Makefiles (like automake-generated ones) can have hundreds of
    # variable references in a single command line, so we need a high limit
    my $max_iterations = 500;
    my $iterations = 0;

    # Expand $(function args) and $(VAR) references
    while ($text =~ /\$\(/) {
        # Resolve any automatic variables that appeared from the previous expansion
        if (%auto_vars) {
            for my $var (keys %auto_vars) {
                $text =~ s/\$\Q$var\E/$auto_vars{$var}/g;
            }
        }
        if (++$iterations > $max_iterations) {
            warn "Warning: expand_vars hit iteration limit ($max_iterations), stopping expansion\n";
            warn "         This may indicate circular variable references or an unsupported make function\n";
            warn "         Remaining unexpanded: " . substr($text, 0, 200) . "...\n" if length($text) > 200;
            warn "         Iteration count: $iterations\n";
            last;
        }

        # Find the matching closing paren for balanced extraction
        my $start = index($text, '$(');
        last if $start < 0;

        my $pos = $start + 2;  # Start after '$('
        my $depth = 1;
        my $len = length($text);

        while ($pos < $len && $depth > 0) {
            my $char = substr($text, $pos, 1);
            # Count ALL parentheses, not just $() - shell commands can have
            # bare parens like ( md5sum ... ) which must be balanced
            if ($char eq '(') {
                $depth++;
            } elsif ($char eq ')') {
                $depth--;
            }
            $pos++;
        }

        if ($depth != 0) {
            # Unbalanced parentheses, skip this one
            warn "Warning: Unbalanced parentheses in: " . substr($text, $start, 50) . "...\n";
            last;
        }

        my $content = substr($text, $start + 2, $pos - $start - 3);
        # Backslash-newline inside a reference is one space (a recipe line
        # `$(if $(X),\<nl>  @echo a,\<nl>  @echo b)`, zstd lib/Makefile)
        $content =~ s/\\\n\s*/ /g;
        my $replacement;

        # Check if it's a function call (contains space or comma)
        # Note: [\w-]+ to match hyphenated functions like filter-out
        if ($content =~ /^([\w-]+)\s+(.+)$/ || $content =~ /^([\w-]+),(.+)$/) {
            my $func = $1;
            my $args_str = $2;

            # Split arguments by comma, but not within nested parentheses
            # Count ALL parens, not just $() - shell commands can have bare parens
            my @args;
            my $depth = 0;
            my $current = '';
            for my $char (split //, $args_str) {
                if ($char eq '(') {
                    $depth++;
                    $current .= $char;
                } elsif ($char eq ')') {
                    $depth--;
                    $current .= $char;
                } elsif ($char eq ',' && $depth == 0) {
                    push @args, $current;
                    $current = '';
                } else {
                    $current .= $char;
                }
            }
            push @args, $current if $current ne '';

            # GNU make splits only as many arguments as the function takes;
            # the last one keeps its commas: `$(shell cc -Wa,--noexecstack ...)`
            # (zstd) ran `cc -Wa` without its 2>/dev/null.
            my %nargs = (
                map({ $_ => 1 } qw(shell info warning error wildcard strip sort
                    words firstword lastword dir notdir suffix basename realpath
                    abspath eval value origin flavor)),
                map({ $_ => 2 } qw(filter filter-out findstring addsuffix
                    addprefix join word file)),
                map({ $_ => 3 } qw(subst patsubst wordlist foreach if)),
            );
            if (my $n = $nargs{$func}) {
                splice(@args, $n - 1, @args - $n + 1, join(',', @args[$n - 1 .. $#args]))
                    if @args > $n;
            }
            push @args, '' if $func eq 'file' && @args == 1 && $args_str =~ /,\s*$/;   # `$(file >f,)`: empty text

            # Strip leading whitespace from the FIRST argument only
            # (the space between the function name and first arg).
            # Subsequent arguments preserve their whitespace per GNU make:
            #   $(subst -, ,text) → space is the replacement, not stripped
            if ($func eq 'foreach' && @args >= 3) {
                # Trim first two args, preserve exact whitespace in third arg (text)
                $args[0] =~ s/^\s+|\s+$//g;
                $args[1] =~ s/^\s+|\s+$//g;
                # $args[2] is NOT trimmed - whitespace is significant
            } else {
                $args[0] =~ s/^\s+// if @args;
            }

            # Recursively expand variables in arguments
            # NOTE: foreach is handled specially - don't pre-expand its arguments
            # if/and/or expand their arguments lazily, as GNU make does
            # (`$(if $(V),$(info ...))` must not print when V is empty).
            unless ($func =~ /^(?:foreach|if|and|or)$/) {
                @args = map { expand_vars($_, $depth + 1) } @args;
            }
            my $lazy = sub { my $v = expand_vars($_[0] // '', $depth + 1); $v };

            # Process gmake functions
            if ($func eq 'patsubst') {
                # $(patsubst pattern,replacement,text)
                if (@args >= 3) {
                    my ($pattern, $repl, $text) = @args;
                    # Convert gmake pattern to regex
                    my $regex = quotemeta($pattern);
                    $regex =~ s/\\%/(.*)/g;
                    $regex = "^$regex\$";
                    my @words = split ' ', $text;
                    @words = map {
                        if (/^$regex/) {
                            my $stem = $1;
                            (my $r = $repl) =~ s/%/$stem/g;
                            $r;
                        } else {
                            $_;
                        }
                    } @words;
                    $replacement = join(' ', @words);
                }
            } elsif ($func eq 'subst') {
                # $(subst from,to,text)
                if (@args >= 3) {
                    my ($from, $to, $text) = @args;
                    $replacement = $text;
                    $replacement =~ s/\Q$from\E/$to/g;
                }
            } elsif ($func eq 'strip') {
                # $(strip string)
                if (@args >= 1) {
                    $replacement = $args[0];
                    $replacement =~ s/^\s+|\s+$//g;
                    $replacement =~ s/\s+/ /g;
                }
            } elsif ($func eq 'findstring') {
                # $(findstring find,in)
                if (@args >= 2) {
                    my ($find, $in) = @args;
                    $replacement = index($in, $find) >= 0 ? $find : '';
                }
            } elsif ($func eq 'filter') {
                # $(filter pattern...,text)
                if (@args >= 2) {
                    my $patterns = $args[0];
                    my $text = $args[1];
                    my @patterns = split ' ', $patterns;
                    my @words = split ' ', $text;
                    my @result;
                    for my $word (@words) {
                        for my $pat (@patterns) {
                            my $regex = quotemeta($pat);
                            $regex =~ s/\\%/.*?/g;
                            if ($word =~ /^$regex$/) {
                                push @result, $word;
                                last;
                            }
                        }
                    }
                    $replacement = join(' ', @result);
                }
            } elsif ($func eq 'filter-out') {
                # $(filter-out pattern...,text)
                if (@args >= 2) {
                    my $patterns = $args[0];
                    my $text = $args[1];
                    my @patterns = split ' ', $patterns;
                    my @words = split ' ', $text;
                    my @result;
                    for my $word (@words) {
                        my $matched = 0;
                        for my $pat (@patterns) {
                            my $regex = quotemeta($pat);
                            $regex =~ s/\\%/.*?/g;
                            if ($word =~ /^$regex$/) {
                                $matched = 1;
                                last;
                            }
                        }
                        push @result, $word unless $matched;
                    }
                    $replacement = join(' ', @result);
                }
            } elsif ($func eq 'sort') {
                # $(sort list)
                if (@args >= 1) {
                    my @words = split ' ', $args[0];
                    my %seen;
                    @words = grep { !$seen{$_}++ } sort @words;
                    $replacement = join(' ', @words);
                }
            } elsif ($func eq 'word') {
                # $(word n,text)
                if (@args >= 2) {
                    my ($n, $text) = @args;
                    $n = make_numeric($n, "invalid first argument to 'word' function");
                    die make_message("*** first argument to 'word' function must be greater than 0.  Stop.") . "\n" if $n < 1;
                    my @words = split ' ', $text;
                    $replacement = $words[$n - 1] // '';
                }
            } elsif ($func eq 'wordlist') {
                # $(wordlist s,e,text)
                if (@args >= 3) {
                    my ($s, $e, $text) = @args;
                    $s = make_numeric($s, "invalid first argument to 'wordlist' function");
                    $e = make_numeric($e, "invalid second argument to 'wordlist' function");
                    die make_message("*** invalid first argument to 'wordlist' function: '$s'.  Stop.") . "\n" if $s < 1;
                    die make_message("*** invalid second argument to 'wordlist' function: '$e'.  Stop.") . "\n" if $e < 0;
                    my @words = split ' ', $text;
                    my @result = $e >= $s ? @words[($s-1)..($e-1)] : ();
                    $replacement = join(' ', grep defined, @result);
                }
            } elsif ($func eq 'words') {
                # $(words text)
                if (@args >= 1) {
                    my @words = split ' ', $args[0];
                    $replacement = scalar(@words);
                }
            } elsif ($func eq 'firstword') {
                # $(firstword names...)
                if (@args >= 1) {
                    my @words = split ' ', $args[0];
                    $replacement = $words[0] || '';
                }
            } elsif ($func eq 'lastword') {
                # $(lastword names...)
                if (@args >= 1) {
                    my @words = split ' ', $args[0];
                    $replacement = $words[-1] || '';
                }
            } elsif ($func eq 'dir') {
                # $(dir names...)
                if (@args >= 1) {
                    my @words = split ' ', $args[0];
                    @words = map { m{(.*/)} ? $1 : './' } @words;
                    $replacement = join(' ', @words);
                }
            } elsif ($func eq 'notdir') {
                # $(notdir names...)
                if (@args >= 1) {
                    my @words = split ' ', $args[0];
                    @words = map { s{.*/}{}r } @words;
                    $replacement = join(' ', @words);
                }
            } elsif ($func eq 'suffix') {
                # $(suffix names...)
                if (@args >= 1) {
                    my @words = split ' ', $args[0];
                    @words = map { /(\.[^.\/]*)$/ ? $1 : '' } @words;
                    $replacement = join(' ', @words);
                }
            } elsif ($func eq 'basename') {
                # $(basename names...)
                if (@args >= 1) {
                    my @words = split ' ', $args[0];
                    @words = map { s/\.[^.\/]*$//r } @words;
                    $replacement = join(' ', @words);
                }
            } elsif ($func eq 'addsuffix') {
                # $(addsuffix suffix,names...)
                if (@args >= 2) {
                    my ($suffix, $names) = @args;
                    my @words = split ' ', $names;
                    @words = map { $_ . $suffix } @words;
                    $replacement = join(' ', @words);
                }
            } elsif ($func eq 'addprefix') {
                # $(addprefix prefix,names...)
                if (@args >= 2) {
                    my ($prefix, $names) = @args;
                    my @words = split ' ', $names;
                    @words = map { $prefix . $_ } @words;
                    $replacement = join(' ', @words);
                }
            } elsif ($func eq 'join') {
                # $(join list1,list2)
                if (@args >= 2) {
                    my @list1 = split ' ', $args[0];
                    my @list2 = split ' ', $args[1];
                    my @result;
                    for (my $i = 0; $i < @list1 || $i < @list2; $i++) {
                        push @result, ($list1[$i] // '') . ($list2[$i] // '');
                    }
                    $replacement = join(' ', @result);
                }
            } elsif ($func eq 'wildcard') {
                # $(wildcard pattern...) — GNU make only returns names of
                # files that actually exist. Perl's glob() returns a
                # non-wildcard pattern verbatim even when the file is
                # missing, so filter to -e.
                if (@args >= 1) {
                    my @patterns = split ' ', $args[0];
                    my @files;
                    for my $pattern (@patterns) {
                        push @files, grep { -e $_ } glob($pattern);
                    }
                    $replacement = join(' ', @files);
                }
            } elsif ($func eq 'shell') {
                # $(shell command)
                if (@args >= 1) {
                    my $cmd = unescape_dollars($args[0]);
                    $replacement = run_make_shell($cmd);
                    # Replayed when the parse is loaded from the cache (side
                    # effects such as redis's mkreleasehdr.sh writing release.h)
                    push @parse_shell_log, [$cmd, $replacement] if $in_parse;
                }
            } elsif ($func eq 'foreach') {
                # $(foreach var,list,text)
                # NOTE: Arguments are NOT pre-expanded for foreach
                if (@args >= 3) {
                    my ($var, $list, $text) = @args;
                    # Expand the list to get the words to iterate over
                    $list = expand_vars($list, $depth + 1);
                    my @words = split ' ', $list;
                    my @results;
                    for my $word (@words) {
                        # Skip empty words
                        next if $word eq '';
                        # Temporarily set the loop variable
                        my $saved_val = $MV{$var};
                        $MV{$var} = $word;
                        # Expand the text with the loop variable set
                        # Note: text was NOT pre-expanded, so $(var) will be found
                        my $expanded = expand_vars($text, $depth + 1);
                        push @results, $expanded;
                        # Restore previous value
                        if (defined $saved_val) {
                            $MV{$var} = $saved_val;
                        } else {
                            delete $MV{$var};
                        }
                    }

                    # GNU make separates the results with a single space
                    $replacement = join(' ', @results);
                }
            } elsif ($func eq 'realpath') {
                # $(realpath names...)
                if (@args >= 1) {
                    use Cwd 'abs_path';
                    my @paths = split ' ', $args[0];
                    my @resolved;
                    for my $path (@paths) {
                        next if $path eq '';
                        # abs_path returns undef if path doesn't exist
                        my $resolved = abs_path($path);
                        push @resolved, $resolved if defined $resolved;
                    }
                    $replacement = join(' ', @resolved);
                }
            } elsif ($func eq 'abspath') {
                # $(abspath names...)
                if (@args >= 1) {
                    # On the text, as GNU make does: no file system look-up,
                    # no symbolic links resolved (that is realpath's job).
                    my $base = (defined $MV{CURDIR} && $MV{CURDIR} =~ m{^/}) ? $MV{CURDIR} : getcwd();
                    my @resolved;
                    for my $path (split ' ', $args[0]) {
                        next if $path eq '';
                        push @resolved, text_abspath($path, $base);
                    }
                    $replacement = join(' ', @resolved);
                }
            } elsif ($func eq 'or') {
                # $(or cond1[,cond2[,...]]) — first non-empty arg, else ''
                $replacement = '';
                for my $a (@args) {
                    my $v = $lazy->($a);
                    if ($v =~ /\S/) { $replacement = $v; last; }
                }
            } elsif ($func eq 'and') {
                # $(and cond1[,cond2[,...]]) — last arg if all non-empty, else ''
                $replacement = '';
                for my $a (@args) {
                    my $v = $lazy->($a);
                    if ($v !~ /\S/) { $replacement = ''; last; }
                    $replacement = $v;
                }
            } elsif ($func eq 'if') {
                # $(if cond,then[,else]) — cond already expanded
                if (@args >= 2) {
                    $replacement = $lazy->($args[0]) =~ /\S/
                                   ? $lazy->($args[1])
                                   : (@args >= 3 ? $lazy->(join(',', @args[2 .. $#args])) : '');
                }
            } elsif ($func eq 'error') {
                # $(error message): make stops here. die: the batch run
                # prints it and exits 2; a persistent smak reports it and
                # stays up.
                $parse_side_effects = 1;
                die make_message('*** ' . unescape_dollars(join(',', @args)) . '.  Stop.') . "\n";
            } elsif ($func eq 'file') {
                # $(file >f,text) $(file >>f,text) $(file <f), as make
                $parse_side_effects = 1;
                $replacement = make_file_function(@args);
            } elsif ($func eq 'warning') {
                $parse_side_effects = 1;
                warn make_message(unescape_dollars(join(',', @args))) . "\n";
                $replacement = '';
            } elsif ($func eq 'call') {
                # $(call var,a1,a2,...): var's value with $(0), $(1).. bound
                my ($var, @cargs) = @args;
                $var =~ s/^\s+|\s+$//g;
                my $body = $cmd_vars{$var} // $MV{$var} // '';
                my %saved;
                my @keys = (0 .. ($#cargs + 1 > 9 ? $#cargs + 1 : 9));
                for my $n (@keys) { $saved{$n} = $MV{$n} if exists $MV{$n}; }
                $MV{0} = $var;
                for my $n (1 .. 9) { $MV{$n} = $n <= @cargs ? $cargs[$n - 1] : ''; }
                for my $n (10 .. @cargs) { $MV{$n} = $cargs[$n - 1]; }
                $replacement = expand_vars(format_output($body), $depth + 1);
                for my $n (@keys) {
                    if (exists $saved{$n}) { $MV{$n} = $saved{$n}; } else { delete $MV{$n}; }
                }
            } elsif ($func eq 'eval') {
                # Parse the (already expanded) text as makefile lines; $$ in
                # it has become $ by now.
                my $text = join(',', @args);
                $text =~ s/\x00DOLLAR\x00/\$/g;
                push @eval_lines, split(/\n/, $text);
                $replacement = '';
            } elsif ($func eq 'value') {
                my $var = $args[0]; $var =~ s/^\s+|\s+$//g;
                $replacement = format_output($cmd_vars{$var} // $MV{$var} // '');
            } elsif ($func eq 'origin') {
                my $var = $args[0]; $var =~ s/^\s+|\s+$//g;
                $replacement = exists $cmd_vars{$var} ? 'command line'
                             : is_env_value($var) ? 'environment'
                             : exists $MV{$var} ? 'file'
                             : exists $ENV{$var} ? 'environment' : 'undefined';
            } elsif ($func eq 'flavor') {
                my $var = $args[0]; $var =~ s/^\s+|\s+$//g;
                $replacement = (exists $cmd_vars{$var} || exists $MV{$var}) ? 'recursive' : 'undefined';
            } elsif ($func eq 'info') {
                $parse_side_effects = 1;
                print STDOUT unescape_dollars(join(',', @args)), "\n";
                $replacement = '';
            } else {
                # Unknown function — do NOT leave $(content) in the text
                # (that's the classic "iteration limit" loop). Emit empty
                # and warn once.
                warn "$MKP: unsupported make function '$func' — treating as empty\n"
                    unless $SmakUnknownFunc{$func}++;
                $replacement = '';
            }
        } elsif ($content =~ /^([\w.]+|[@<^+*?]):([^=]*)=(.*)$/) {
            # Substitution reference: $(VAR:pattern=replacement)
            # $(VAR:.c=.o) is shorthand for $(patsubst %.c,%.o,$(VAR));
            # also on automatic variables: $(@:%.o=%.d) (jemalloc)
            my ($var, $from, $to) = ($1, $2, $3);
            # the pattern and replacement may hold references themselves:
            # jemalloc's $(C_SRCS:$(srcroot)%.c=$(objroot)%.sym)
            $from = expand_vars($from, $depth + 1) if $from =~ /\$/;
            $to   = expand_vars($to,   $depth + 1) if $to   =~ /\$/;
            my $val = $var =~ /^[@<^+*?]$/ ? ($auto_vars{$var} // '')
                    : ($cmd_vars{$var} // $MV{$var} // '');
            $val = format_output($val);
            $val = expand_vars($val, $depth + 1);
            # If pattern doesn't contain %, it's a suffix substitution:
            # $(VAR:.c=.o) → $(patsubst %.c,%.o,$(VAR))
            if ($from !~ /%/) {
                $from = "%$from";
                $to = "%$to";
            }
            my $regex = quotemeta($from);
            $regex =~ s/\\%/(.*)/g;
            $regex = "^$regex\$";
            my @words = split ' ', $val;
            @words = map {
                if (/^$regex/) {
                    my $stem = $1;
                    (my $r = $to) =~ s/%/$stem/g;
                    $r;
                } else {
                    $_;
                }
            } @words;
            $replacement = join(' ', @words);
        } elsif ($content =~ /^([@<^+*?])([DF])$/ && exists $auto_vars{$1}) {
            # $(@D) $(<F) ...: directory / file part of each word (jemalloc:
            # `mkdir -p $(@D)`)
            my $part = $2;
            my @w = split ' ', ($auto_vars{$1} // '');
            $replacement = join(' ', map {
                my ($d, $f) = m{^(.*)/([^/]*)$} ? ($1 eq '' ? '/' : $1, $2) : ('.', $_);
                $part eq 'D' ? $d : $f
            } @w);
        } else {
            # Simple variable reference
            # Check command-line variables first, then Makefile variables
            $replacement = $content eq '.VARIABLES'
                ? join(' ', grep { !/^(?:\d+|SMAK_\w*)$/ } sort keys %{{ %ENV, %MV, %cmd_vars }})
                : $cmd_vars{$content} // $MV{$content} // '';
            # Convert any $MV{...} in the value to $(...) so they can be expanded
            $replacement = format_output($replacement);
        }

        # Replace in text using substring positions
        $replacement //= '';
        my $match_len = $pos - $start;
        $text = substr($text, 0, $start) . $replacement . substr($text, $pos);
    }

    # The last replacement may have brought in automatic variables
    # (OUTPUT_OPTION = -o $@) after the loop's last substitution pass.
    if (%auto_vars) {
        for my $var (keys %auto_vars) {
            $text =~ s/\$\Q$var\E/$auto_vars{$var}/g;
        }
    }

    return $text;
}

sub format_output {
    my ($text) = @_;
    # Convert $MV{VAR} back to $(VAR) for display/expansion
    $text =~ s/\$MV\{([^}]+)\}/\$($1)/g;
    # Also convert shell-style ${VAR} to $(VAR) for uniform handling
    # This handles autoconf-generated Makefiles that use ${prefix}, ${exec_prefix}, etc.
    $text =~ s/\$\{(\w+)\}/\$($1)/g;
    return $text;
}

# $$ in a makefile is a literal $; it is carried as \x00DOLLAR\x00 until the
# text reaches the shell or the user.
# True when $text ends inside an unclosed $(...) or ${...} reference.
sub open_make_ref {
    my ($text) = @_;
    my @stack;
    while ($text =~ /(\$\$|\$[({]|[({]|[)}])/g) {
        my $t = $1;
        next if $t eq '$$';
        if ($t eq '$(' || $t eq '${') { push @stack, $t eq '$(' ? ')' : '}'; }
        elsif ($t eq '(' || $t eq '{') { push @stack, $t eq '(' ? ')' : '}' if @stack; }
        elsif (@stack && $t eq $stack[-1]) { pop @stack; }
    }
    return scalar @stack;
}

sub unescape_dollars {
    my ($s) = @_;
    return $s unless defined $s;
    $s =~ s/\x00DOLLAR\x00/\$/g;
    $s =~ s/\x00BSNL\x00/\\\n/g;   # a recipe's backslash-newline
    return $s;
}

sub transform_make_vars {
    my ($text) = @_;
    # Transform $$ to a placeholder to protect it from further expansion
    # In Makefiles, $$ means a literal $ that should be passed to the shell
    $text =~ s/\$\$/\x00DOLLAR\x00/g;

    # Transform $(VAR) to $MV{VAR} with proper nested parenthesis handling
    my $result = '';
    my $pos = 0;
    my $len = length($text);

    while ($pos < $len) {
        # Look for $(
        my $start = index($text, '$(', $pos);
        if ($start < 0) {
            # No more $(...) patterns, append rest of text
            $result .= substr($text, $pos);
            last;
        }

        # Append text before $(
        $result .= substr($text, $pos, $start - $pos);

        # Find matching closing paren
        my $scan_pos = $start + 2;
        my $depth = 1;

        while ($scan_pos < $len && $depth > 0) {
            my $char = substr($text, $scan_pos, 1);
            # Count ALL parentheses, not just $() - shell commands can contain
            # bare parens like ( md5sum ... ) which must be balanced
            if ($char eq '(') {
                $depth++;
            } elsif ($char eq ')') {
                $depth--;
            }
            $scan_pos++;
        }

        if ($depth == 0) {
            # Found balanced parentheses, extract content
            my $content = substr($text, $start + 2, $scan_pos - $start - 3);

            # Check if this is a function call - don't transform those
            # Function calls have format: $(func arg...) or $(func,arg,...)
            my @known_funcs = qw(patsubst subst strip findstring filter filter-out
                sort word wordlist words firstword lastword dir notdir suffix
                basename addsuffix addprefix join wildcard shell foreach
                realpath abspath if or and call value eval origin flavor info warning error);
            my $is_func = 0;
            for my $func (@known_funcs) {
                if ($content =~ /^\Q$func\E[\s,]/) {
                    $is_func = 1;
                    last;
                }
            }

            if ($is_func) {
                # Leave function calls as-is for expand_vars to handle
                $result .= '$(' . $content . ')';
            } else {
                # Convert variable references to $MV{...}
                $result .= '$MV{' . $content . '}';
            }
            $pos = $scan_pos;
        } else {
            # Unbalanced, just copy the $( and continue
            $result .= '$(';
            $pos = $start + 2;
        }
    }

    $text = $result;

    # Transform $X (single-letter variables) to $MV{X}, but not automatic vars like $@, $<, $^, $*, $?
    # Automatic variables are handled separately in expand_vars
    $text =~ s/\$([A-Za-z0-9_])(?![A-Za-z0-9_{])/\$MV{$1}/g;

    # $$ stays as the \x00DOLLAR\x00 placeholder through every later
    # expansion (a bare $ would make `$$(cmd)` look like a make function the
    # next time the text is expanded); unescape_dollars() turns it into $
    # where the text is executed or shown.
    return $text;
}

our @remake_includes;   # [path, optional] of included makefiles not found while parsing

# Parse ifeq/ifneq argument string into (arg1, arg2)
# Handles: (arg1,arg2) with nested $() and quoted forms "a" "b", 'a' 'b'
# Returns (arg1, arg2) or () on parse failure
sub parse_ifeq_args {
    my ($args) = @_;
    $args =~ s/^\s+//;

    # Quoted forms: "arg1" "arg2" or 'arg1' 'arg2'
    if ($args =~ /^"([^"]*)"\s+"([^"]*)"$/ || $args =~ /^'([^']*)'\s+'([^']*)'$/) {
        return ($1, $2);
    }

    # Parenthesized form: (arg1,arg2) - must track $() nesting
    if ($args =~ /^\(/) {
        my $inner = substr($args, 1);  # skip opening paren
        # Remove trailing ) and whitespace
        $inner =~ s/\)\s*$// or return ();
        # Find the splitting comma: outside of any $() nesting
        my $depth = 0;
        my $len = length($inner);
        for (my $i = 0; $i < $len; $i++) {
            my $ch = substr($inner, $i, 1);
            if ($ch eq '$' && $i + 1 < $len && substr($inner, $i + 1, 1) eq '(') {
                $depth++;
                $i++;  # skip the (
            } elsif ($ch eq '(' && $depth > 0) {
                $depth++;
            } elsif ($ch eq ')' && $depth > 0) {
                $depth--;
            } elsif ($ch eq ',' && $depth == 0) {
                return (substr($inner, 0, $i), substr($inner, $i + 1));
            }
        }
    }
    return ();
}

# Split "prereqs ; recipe" at the first ';' outside $(...) and quotes.
# Returns (prereqs, recipe-or-undef).  Target-specific variable lines
# ("target: VAR = a;b") are returned unchanged.
sub split_inline_recipe {
    my ($deps) = @_;
    return ($deps, undef) if $deps !~ /;/;
    return ($deps, undef) if $deps =~ /^\s*(?:(?:export|override|private)\s+)*[^\s:=#;]+\s*(?:[:?+!]|::)?=/;
    my ($depth, $q) = (0, '');
    for my $i (0 .. length($deps) - 1) {
        my $c = substr($deps, $i, 1);
        if ($q) { $q = '' if $c eq $q; next; }
        if ($c eq '"' || $c eq "'") { $q = $c; next; }
        if ($c eq '(' || $c eq '{') { $depth++; next; }
        if ($c eq ')' || $c eq '}') { $depth-- if $depth; next; }
        if ($c eq ';' && !$depth) {
            my $recipe = substr($deps, $i + 1);
            $recipe =~ s/^\s+//;
            return (substr($deps, 0, $i), $recipe);
        }
    }
    return ($deps, undef);
}

# Split a shell command line on top-level `&&` and `;`, ignoring those
# inside quotes, backquotes, $(...) and (...).  Returns the same layout as
# split(/(\s*&&\s*|\s*;\s*)/, $line): command, separator, command, ...
sub split_shell_list {
    my ($line, $and_only) = @_;   # $and_only: split on `&&` but not `;`
    my @out;
    my ($cur, $q, $depth) = ('', '', 0);
    my $len = length $line;
    for (my $i = 0; $i < $len; $i++) {
        my $c = substr($line, $i, 1);
        if ($c eq '\\' && $q ne "'") { $cur .= substr($line, $i, 2); $i++; next; }
        if ($q) { $q = '' if $c eq $q; $cur .= $c; next; }
        if ($c eq '"' || $c eq "'" || $c eq '`') { $q = $c; $cur .= $c; next; }
        if ($c eq '(') { $depth++; $cur .= $c; next; }
        if ($c eq ')') { $depth-- if $depth; $cur .= $c; next; }
        if (!$depth && ((!$and_only && $c eq ';') || substr($line, $i, 2) eq '&&')) {
            my $sep = $c eq ';' ? ';' : '&&';
            $i++ if $sep eq '&&';
            $cur =~ s/\s+$//;
            push @out, $cur, " $sep ";
            $cur = '';
            $i++ while $i + 1 < $len && substr($line, $i + 1, 1) =~ /\s/;
            next;
        }
        $cur .= $c;
    }
    push @out, $cur;
    return @out;
}

# `::=` is POSIX for `:=`.  `VAR != cmd` runs cmd in the shell and assigns
# its output (newlines become spaces) as a recursive variable, like GNU make.
sub normalize_assignment_op {
    my ($op, $value) = @_;
    return (':=', $value) if $op eq '::=' || $op eq ':::=';
    return ($op, $value) unless $op eq '!=';
    my $cmd = expand_vars(format_output(transform_make_vars($value)));
    $cmd =~ s/\x00DOLLAR\x00/\$/g;   # $$ in the makefile is a literal $
    my $out = `$cmd`;
    $out = '' unless defined $out;
    $out =~ s/\n+$//;
    $out =~ s/\n/ /g;
    return ('=', $out);
}

# Remove a make comment: everything from the first `#` not escaped as `\#`
# (GNU make recognizes `#` even inside $(...) and quotes; `\#` is a literal).
sub strip_make_comment {
    my ($line) = @_;
    return $line unless $line =~ /#/;
    my $out = '';
    my $len = length $line;
    my @open;   # closers of the $( / ${ references we are inside
    for (my $i = 0; $i < $len; $i++) {
        my $c = substr($line, $i, 1);
        if ($c eq '\\' && $i + 1 < $len && substr($line, $i + 1, 1) eq '#') {
            $out .= '#';
            $i++;
            next;
        }
        if ($c eq '$' && $i + 1 < $len && substr($line, $i + 1, 1) =~ /([({])/) {
            push @open, $1 eq '(' ? ')' : '}';
            $out .= $c . $1;
            $i++;
            next;
        }
        if (@open && ($c eq '(' || $c eq '{')) { push @open, $c eq '(' ? ')' : '}'; }
        elsif (@open && $c eq $open[-1]) { pop @open; }
        # Inside a reference or function call # is literal (GNU make):
        # $(shell cmd # comment for the shell)
        last if $c eq '#' && !@open;
        $out .= $c;
    }
    return $out;
}


# Physical-line reader for the makefile parsers: lines produced by $(eval)
# come first, then the file.
sub make_line_reader {
    my ($fh) = @_;
    my @pending;
    return sub {
        unshift @pending, splice(@eval_lines) if @eval_lines;
        my $line;
        if (@pending) { $line = shift @pending; }
        else { $line = <$fh>; $reader_line++ if defined $line; }
        # a cached parse of this makefile holds for the same goals only
        $goals_mentioned = 1 if defined $line && index($line, 'MAKECMDGOALS') >= 0;
        return $line;
    };
}

# True for a line consisting only of $(...) / ${...} references (no rule or
# assignment), e.g. `$(eval $(call static_library,liblz4.a,$(OBJS)))`.
sub is_bare_expansion_line {
    my ($line) = @_;
    return 0 unless $line =~ /^\s*\$[({]/;
    my $rest = '';
    my $len = length $line;
    for (my $i = 0; $i < $len; $i++) {
        my $c = substr($line, $i, 1);
        if ($c eq '$' && $i + 1 < $len && substr($line, $i + 1, 1) =~ /[({]/) {
            my $open = substr($line, $i + 1, 1);
            my $close = $open eq '(' ? ')' : '}';
            my $depth = 0;
            my $k = $i + 1;
            for (; $k < $len; $k++) {
                my $d = substr($line, $k, 1);
                $depth++ if $d eq $open;
                $depth-- if $d eq $close;
                last if $depth == 0;
            }
            return 0 if $depth;   # unbalanced
            $i = $k;
            next;
        }
        $rest .= $c;
    }
    return $rest !~ /\S/;
}

# define NAME [=|:=|::=|+=|?=] ... endef.  Returns 1 if $line started one
# (the body is consumed from $read_line either way).
sub handle_define {
    my ($line, $read_line, $active) = @_;
    return 0 unless $line =~ /^\s*(?:override\s+|export\s+)*define\s+([A-Za-z_][A-Za-z0-9_.-]*)\s*(::=|[:?+!]?=)?\s*$/;
    my ($var, $op) = ($1, $2 // '=');
    $op = ':=' if $op eq '::=';
    my @body;
    my $nest = 0;
    while (defined(my $dl = $read_line->())) {
        chomp $dl;
        if ($dl =~ /^\s*endef\b/) { last unless $nest--; }
        $nest++ if $dl =~ /^\s*define\s/;
        push @body, $dl;
    }
    return 1 unless $active;
    my $value = join("\n", @body);
    if ($op eq ':=') {
        my $expanded = expand_vars(format_output(transform_make_vars($value)));
        $MV{$var} = transform_make_vars($expanded);
    } elsif ($op eq '+=') {
        my $add = transform_make_vars($value);
        if (exists $MV{$var} && $MV{$var} ne '') {
            $MV{$var} .= "\n$add";
        } else {
            $MV{$var} = $add;
        }
    } elsif ($op eq '?=') {
        unless (var_has_value($var)) {
            $MV{$var} = transform_make_vars($value);
        }
    } else {
        $MV{$var} = transform_make_vars($value);
    }
    warn "DEBUG: define $var $op ... endef (" . scalar(@body) . " lines)\n" if $ENV{SMAK_DEBUG};
    return 1;
}

# Split make words on whitespace outside $(...) / ${...}, so a prerequisite
# like $(CACHE_ROOT)/$(call HASH_FUNC,$(1),$(2) $(CFLAGS))/$(1) stays whole.
# make expands wildcards in prerequisites (redis: `commands.def:
# commands/*.json`); a pattern matching nothing stays as written. The
# directory is recorded so a cached parse notices added or removed files.
sub glob_prereqs {
    my @out;
    for my $w (@_) {
        if ($w =~ /[*?\[]/ && $w !~ /[%\$\x00]/) {
            require File::Glob;
            my @g = File::Glob::bsd_glob($w);
            if (@g) {
                (my $d = $w) =~ s{/[^/]*$}{};
                record_parsed_file($d eq $w ? '.' : $d);
                push @out, sort @g;
                next;
            }
        }
        push @out, $w;
    }
    return @out;
}

# Assignment prefixes outside recipes: `export VAR = v` and `override VAR
# = v` fall through to the assignment (git: `override
# COMPUTE_HEADER_DEPENDENCIES = yes` inside ifeq); `export VAR ...` and
# `unexport VAR ...` are whole directives ('skip'). The exported names are
# recorded for apply_exports. Returns 'override', 'skip' or ''.
sub strip_assignment_prefixes {
    my ($lref) = @_;
    my $override = 0;
    while ($$lref =~ /^[ \t]*(export|override|unexport)[ \t]+(.*)$/) {
        my ($kw, $rest) = ($1, $2);
        if ($kw eq 'unexport') { note_exports(0, $rest); return 'skip'; }
        if ($rest =~ /^(?:(?:export|override)[ \t]+)*([A-Za-z_][A-Za-z0-9_]*)\s*(?:::=|[:?+!]?=)/) {
            $override = 1 if $kw eq 'override';
            $exported_vars{$1} = 1 if $kw eq 'export';
            $$lref = $rest;
            next;
        }
        if ($kw eq 'export') { note_exports(1, $rest); return 'skip'; }
        last;   # `override define ...` is handled with define
    }
    return $override ? 'override' : '';
}

# `override VAR ...`: the makefile's value wins over a command-line one (for
# += it is appended to the command-line value)
sub apply_override {
    my ($var, $op) = @_;
    return unless exists $cmd_vars{$var};
    $MV{$var} = transform_make_vars($cmd_vars{$var}) if $op eq '+=';
    delete $cmd_vars{$var};
}

sub split_make_words {
    my ($str) = @_;
    my @w;
    my ($cur, $depth) = ('', 0);
    my $len = length($str // '');
    for (my $i = 0; $i < $len; $i++) {
        my $c = substr($str, $i, 1);
        if ($c eq '$' && $i + 1 < $len && substr($str, $i + 1, 1) =~ /[({]/) {
            $depth++; $cur .= $c . substr($str, $i + 1, 1); $i++; next;
        }
        if ($depth && ($c eq '(' || $c eq '{')) { $depth++; }
        elsif ($depth && ($c eq ')' || $c eq '}')) { $depth--; }
        if (!$depth && $c =~ /\s/) {
            push @w, $cur if $cur ne '';
            $cur = '';
            next;
        }
        $cur .= $c;
    }
    push @w, $cur if $cur ne '';
    return @w;
}

# Index of the first $ch outside $(...) / ${...}, or undef.
sub toplevel_index {
    my ($str, $ch) = @_;
    my $depth = 0;
    my $len = length($str // '');
    for (my $i = 0; $i < $len; $i++) {
        my $c = substr($str, $i, 1);
        if ($c eq '$' && $i + 1 < $len && substr($str, $i + 1, 1) =~ /[({]/) { $depth++; $i++; next; }
        if ($depth && ($c eq '(' || $c eq '{')) { $depth++; next; }
        if ($depth && ($c eq ')' || $c eq '}')) { $depth--; next; }
        return $i if !$depth && $c eq $ch;
    }
    return undef;
}

# `vpath pattern dirs...` (dirs separated by blanks or colons; entries
# accumulate), `vpath pattern` (clear it) and bare `vpath` (clear all).
# Used by both the main and the included-makefile parser.
sub handle_vpath_line {
    my ($line) = @_;
    # (indented inside a conditional too: redis's `\tvpath %.c ../modules/..`)
    return 0 unless $line =~ /^\s*vpath(?:\s+(\S+)(?:\s+(.*?))?)?\s*$/;
    my ($pattern, $directories) = ($1, $2);
    if (!defined $pattern) { %vpath = (); return 1; }
    if (!defined $directories || $directories !~ /\S/) { delete $vpath{$pattern}; return 1; }
    $directories = expand_dep_text(transform_make_vars($directories));
    my @dirs = grep { $_ ne '' } split /[\s:]+/, $directories;
    push @{$vpath{$pattern}}, @dirs;
    print STDERR "DEBUG: vpath $pattern += " . join(", ", @dirs) . " (total: " . join(", ", @{$vpath{$pattern}}) . ")\n" if $ENV{SMAK_DEBUG};
    return 1;
}

# Static pattern rule `TARGETS: TARGET-PATTERN: PREREQ-PATTERNS` (jemalloc:
# `$(C_OBJS): src/%.o: src/%.c`, and `$(C_OBJS): %.o:` carrying the recipe).
# Returns the equivalent explicit lines -- `target: prereqs` for each target,
# then `TARGETS:` to take the recipe that follows -- or () if the rule is
# not one. Stems are recorded for $*.
# The prerequisites of the rule with the recipe come first (make: $< is its
# first prerequisite): move them, appended last, to the front.
our %static_prereqs;
# VPATH: searched for every file after the vpath directives. Kept under its
# own key, recomputed from the whole expanded value after each assignment, in
# the makefile or in an included one (iverilog: `VPATH = $(srcdir)
# $(srcdir)/libmisc` with srcdir=. must give ./libmisc/x.cc, as make spells it)
sub update_vpath_var {
    my @dirs = grep { $_ ne '' } split /[\s:]+/, expand_dep_text($MV{VPATH} // '');
    if (@dirs) { $vpath{"\tVPATH"} = \@dirs } else { delete $vpath{"\tVPATH"} }
    warn "DEBUG: VPATH set to " . join(", ", @dirs) . " (vpath % pattern)\n" if $ENV{SMAK_DEBUG};
}

sub front_recipe_prereqs {
    my ($key, @mine) = @_;
    my $all = $fixed_deps{$key};
    return unless @mine && $all && @$all > @mine;
    my @rest = @$all;
    for my $m (reverse @mine) {   # drop the last occurrence of each
        for (my $i = $#rest; $i >= 0; $i--) {
            if ($rest[$i] eq $m) { splice(@rest, $i, 1); last; }
        }
    }
    @$all = (@mine, @rest);
}

sub static_pattern_lines {
    # $key_mk: the makefile rules are keyed by (the top one, also while an
    # included file is read)
    my ($targets_str, $deps_str, $inline_recipe, $key_mk) = @_;
    $key_mk //= $makefile;
    my $c = toplevel_index($deps_str, ':');
    return () unless defined $c;
    return () if substr($deps_str, $c + 1, 1) eq '=';      # `t: VAR := x`
    my $tpat = substr($deps_str, 0, $c);
    $tpat =~ s/^\s+|\s+$//g;
    return () unless $tpat =~ /%/ && $tpat !~ /\s/;
    my $prereqs = substr($deps_str, $c + 1);
    my ($pre, $post) = split /%/, $tpat, 2;
    my @lines;
    my @targets = grep { $_ ne '' } split ' ', $targets_str;
    for my $t (@targets) {
        next unless $t =~ /^\Q$pre\E(.*)\Q$post\E$/s;
        my $stem = $1;
        $static_stem{"$key_mk\t$t"} = $stem;
        my @words = map { my $w = $_; $w =~ s/%/$stem/ unless $w eq '|'; $w } split ' ', $prereqs;
        # already expanded: keep a literal $ literal when the line is re-read
        push @lines, join(' ', $t . ':', @words) =~ s/\$/\$\$/gr;
        my @normal = @words;
        splice(@normal, $_) for grep { $normal[$_] eq '|' } reverse 0 .. $#normal;
        $static_prereqs{"$key_mk\t$t"} = \@normal;   # its recipe's (front_recipe_prereqs)
    }
    push @lines, join(' ', @targets) . ':' . (defined $inline_recipe ? " ; $inline_recipe" : '');
    return @lines;
}

# GNU make remakes an included makefile that is missing but has a rule
# (redis: `-include Makefile.dep` with `Makefile.dep: ; $(CC) -MM ... >
# Makefile.dep`) and then reads the makefiles again. Called once after the
# top-level parse; returns the number of files remade.
# Does pattern rule $pkey, matched with $stem, have a recipe and a variant
# whose prerequisites all exist or can be made?
sub pattern_rule_viable {
    my ($pkey, $stem) = @_;
    my $r = $pattern_rule{$pkey};
    my @rules = ref $r ? @$r : ($r // '');
    my $d = $pattern_deps{$pkey} || [];
    my @variants = (@$d && ref $d->[0]) ? @$d : ($d);
    for my $i (0 .. $#rules) {
        next unless ($rules[$i] // '') =~ /\S/;
        my $ok = 1;
        for my $p (@{$variants[$i] || []}) {
            (my $f = $p) =~ s/%/$stem/g;
            $f = expand_vars(format_output($f)) if $f =~ /\$/;
            for my $w (split ' ', $f) {
                next if -e $w || prereq_can_be_built($w);
                $ok = 0; last;
            }
            last unless $ok;
        }
        return 1 if $ok;
    }
    return 0;
}

sub remake_missing_includes {
    my ($makefile_path) = @_;
    return 0 if $dry_run_mode || !@remake_includes;
    my @todo = @remake_includes;
    my $remade = 0;
    for my $inc (@todo) {
        my ($path, $optional, $name) = @$inc;
        $name //= $path;
        next if -e $path || -e $name;
        my $key = "$makefile\t$name";
        # A pattern rule applies only if its prerequisites exist or can be
        # made (jemalloc: `test/unit/%: test/unit/%.o` does not make a0.d)
        my $has_rule = (exists $fixed_rule{$key} && $fixed_rule{$key} =~ /\S/)
                    || grep { pattern_rule_viable($_->[0], $_->[1]) } find_matching_patterns($name);
        if (!$has_rule) {
            warn "$MKP: $path: No such file or directory\n" unless $optional;
            next;
        }
        eval { local $job_server_socket; build_target($name) };
        $remade++ if -e $path || -e $name;
    }
    if ($remade) {
        my $cache = get_cache_file($makefile_path);
        unlink $cache if $cache;
        parse_makefile($makefile_path);
    }
    return $remade;
}

sub parse_makefile {
    my ($makefile_path) = @_;
    $mentioned_built = 0;   # is_mentioned() rebuilds its set

    $makefile = $makefile_path;
    undef $default_target;
    $parse_side_effects = 0;
    local $in_parse = 1;
    local $parse_file = $makefile_path;
    local ($parse_line, $reader_line) = (0, 0);
    undo_exports();   # of an earlier parse in this process

    # Always initialize ignore_dirs from environment (not saved in cache)
    # This ensures SMAK_IGNORE_DIRS is respected even when using cached state
    init_ignore_dirs();

    # Try to load from cache if available and valid
    if (load_state_cache($makefile_path)) {
        warn "DEBUG: Using cached state, skipping parse\n" if $ENV{SMAK_DEBUG};

        # Ensure inactive patterns are detected even if cache didn't have them
        # (handles old caches created before this feature)
        if (!%inactive_patterns) {
            warn "DEBUG: Cache missing inactive patterns, detecting now\n" if $ENV{SMAK_DEBUG};
            detect_inactive_patterns();
        }

        apply_exports();
        return;  # Cache loaded successfully, skip parsing
    }

    # Reset state (must re-undef $default_target because a failed cache load
    # via 'do' may have set it as a side effect)
    undef $default_target;
    %fixed_rule = ();
    %rule_locs = ();
    %recipe_locs_by_text = ();
    %fixed_deps = ();
    %pattern_rule = ();
    %pattern_deps = ();
    %pseudo_rule = ();
    %pseudo_deps = ();
    %MV = ();
    @modifications = ();
    %parsed_file_mtimes = ();
    # Everything else the cache holds, or a failed cache load (and a
    # re-parse in the same process) leaves entries that the parse appends to
    %fixed_order_only = ();
    %pattern_order_only = ();
    %pattern_meta = ();
    %grouped_siblings = ();
    $second_expansion = 0;
    @se_key_order = ();
    %pattern_cancelled = ();
    %pseudo_order_only = ();
    %multi_output_siblings = ();
    %target_specific_vars = ();
    %vpath = ();
    %static_stem = ();
    %static_prereqs = ();
    @parse_shell_log = ();
    @remake_includes = ();
    %exported_vars = ();
    $goals_mentioned = 0;

    # Reset suffix rules - initialize with GNU make default suffixes
    # These are the common suffixes used in C/C++ development
    @suffixes = qw(.out .a .ln .o .c .cc .C .cpp .cxx .h .s .S);
    %suffix_rule = ();
    %suffix_deps = ();

    # Set default built-in make variables
    # Use the actual invocation command for recursive makes
    # Check environment variable set by wrapper script, otherwise use $0
    $MV{MAKE} = $ENV{SMAK_INVOKED_AS} || $0;
    $MV{SHELL} = '/bin/sh';
    $MV{RM} = 'rm -f';
    $MV{AR} = 'ar';
    $MV{ARFLAGS} = 'rv';   # lz4 hashes $(AR) $(ARFLAGS) into its object dir name
    $MV{LD} = 'ld';
    $MV{OBJC} = 'cc';
    $MV{MAKEINFO} = 'makeinfo';
    $MV{CC} = 'cc';
    $MV{CXX} = 'g++';
    $MV{CPP} = '\$(CC) -E';
    $MV{AS} = 'as';
    $MV{FC} = 'f77';
    $MV{LEX} = 'lex';
    $MV{YACC} = 'yacc';
    $MV{CFLAGS} = '';
    $MV{CXXFLAGS} = '';
    $MV{CPPFLAGS} = '';
    $MV{LDFLAGS} = '';
    $MV{LDLIBS} = '';
    $MV{'COMPILE.c'} = '$(CC) $(CFLAGS) $(CPPFLAGS) $(TARGET_ARCH) -c';
    $MV{'COMPILE.cc'} = '$(CXX) $(CXXFLAGS) $(CPPFLAGS) $(TARGET_ARCH) -c';
    $MV{'LINK.o'} = '$(CC) $(LDFLAGS) $(TARGET_ARCH)';
    # The rest of GNU make's built-in command variables (zstd compiles its
    # .S files with $(COMPILE.S))
    my %builtin_cmd_vars = (
        'COMPILE.C'    => '$(COMPILE.cc)',
        'COMPILE.cpp'  => '$(COMPILE.cc)',
        'COMPILE.S'    => '$(CC) $(ASFLAGS) $(CPPFLAGS) $(TARGET_MACH) -c',
        'COMPILE.s'    => '$(AS) $(ASFLAGS) $(TARGET_MACH)',
        'COMPILE.m'    => '$(OBJC) $(OBJCFLAGS) $(CPPFLAGS) $(TARGET_ARCH) -c',
        'COMPILE.f'    => '$(FC) $(FFLAGS) $(TARGET_ARCH) -c',
        'COMPILE.F'    => '$(FC) $(FFLAGS) $(CPPFLAGS) $(TARGET_ARCH) -c',
        'LINK.c'       => '$(CC) $(CFLAGS) $(CPPFLAGS) $(LDFLAGS) $(TARGET_ARCH)',
        'LINK.cc'      => '$(CXX) $(CXXFLAGS) $(CPPFLAGS) $(LDFLAGS) $(TARGET_ARCH)',
        'LINK.C'       => '$(LINK.cc)',
        'LINK.cpp'     => '$(LINK.cc)',
        'LINK.S'       => '$(CC) $(ASFLAGS) $(CPPFLAGS) $(LDFLAGS) $(TARGET_MACH)',
        'LINK.s'       => '$(CC) $(ASFLAGS) $(LDFLAGS) $(TARGET_MACH)',
        'LINK.m'       => '$(OBJC) $(OBJCFLAGS) $(CPPFLAGS) $(LDFLAGS) $(TARGET_ARCH)',
        'LINK.f'       => '$(FC) $(FFLAGS) $(LDFLAGS) $(TARGET_ARCH)',
        'LINK.F'       => '$(FC) $(FFLAGS) $(CPPFLAGS) $(LDFLAGS) $(TARGET_ARCH)',
        'PREPROCESS.S' => '$(CC) -E $(CPPFLAGS)',
        'LEX.l'        => '$(LEX) $(LFLAGS) -t',
        'YACC.y'       => '$(YACC) $(YFLAGS)',
        'LINT.c'       => '$(LINT) $(LINTFLAGS) $(CPPFLAGS) $(TARGET_ARCH)',
    );
    $MV{$_} //= $builtin_cmd_vars{$_} for keys %builtin_cmd_vars;
    $MV{'OUTPUT_OPTION'} = '-o $@';

    # Set directory variables (PWD and CURDIR should be the same)
    use Cwd 'getcwd';
    $MV{PWD} = getcwd();
    $MV{CURDIR} = getcwd();

    # What GNU make defines about itself; makefiles test these to pick
    # features ($(MAKE_VERSION), $(filter else-if,$(.FEATURES))). Only the
    # features smak implements are listed.
    $MV{MAKE_VERSION} //= $GNU_MAKE_VERSION;
    $MV{MAKE_HOST}    //= make_host();
    $MV{'.FEATURES'}    = $FEATURES;

    # $(MAKEFILE_LIST) is the list of makefiles parsed so far. yosys uses
    # `YOSYS_SRC := $(dir $(firstword $(MAKEFILE_LIST)))` to locate itself.
    $MV{MAKEFILE_LIST} = $makefile_path;

    # The environment's variables override the defaults above; the
    # makefile's assignments override them.
    import_environment();
    $MV{MAKECMDGOALS} = "@cmd_goals" if @cmd_goals;
    $makeoverrides_set = 0;
    define_makeflags();   # $(MAKEFLAGS), $(MFLAGS), $(MAKEOVERRIDES)
    $MV{MAKELEVEL} = $makelevel;

    open(my $fh, '<', $makefile) or die "Cannot open $makefile: $!";

    # Track file mtime and size for cache validation
    use Cwd 'abs_path';
    my $abs_makefile = abs_path($makefile) || $makefile;
    my @st = Time::HiRes::stat($makefile);
    $parsed_file_mtimes{$abs_makefile} = [sprintf('%.6f', $st[9]), $st[7]];  # [mtime, size]

    my @current_targets;  # Array to handle multiple targets (e.g., "target1 target2:")
    my $current_rule = '';
    my @current_rule_locs;
    my $current_type;  # 'fixed', 'pattern', or 'pseudo'
    my @current_deps;  # Track current dependencies for multi-output detection
    my @current_suffix_targets;  # Track suffix rule targets separately

    my $save_current_rule = sub {
        # Save suffix rules first
        for my $suffix_target (@current_suffix_targets) {
            if ($suffix_target =~ /^(\.[^.]+)(\.[^.]+)$/) {
                my ($source_suffix, $target_suffix) = ($1, $2);
                my $suffix_key = "$makefile\t$source_suffix\t$target_suffix";
                $suffix_rule{$suffix_key} = $current_rule;
                if ($ENV{SMAK_DEBUG}) {
                    my $preview = $current_rule;
                    $preview =~ s/\n/\\n/g;  # Show newlines
                    $preview = substr($preview, 0, 100);
                    warn "DEBUG: Saved suffix rule $suffix_target: '$preview' (length=" . length($current_rule) . ")\n";
                }
            }
        }

        return unless @current_targets;
        $recipe_locs_by_text{$current_rule} //= [@current_rule_locs]
            if @current_rule_locs && $current_rule =~ /\S/;

        # Detect multi-output pattern rules
        # If we have multiple pattern targets with the same prerequisites and command,
        # they form a multi-output group (e.g., parse%cc parse%h: parse%y)
        my @pattern_targets = grep { classify_target($_) eq 'pattern' } @current_targets;
        if (@pattern_targets > 1) {
            # Get current prerequisites
            # We'll create a group key based on the makefile and prerequisites
            my $prereqs_key = join(',', @current_deps);
            my $group_key = "$makefile\t$prereqs_key\t$current_rule";

            # Store all targets in this group
            $multi_output_groups{$group_key} = [@pattern_targets];

            # Create reverse mapping: each target -> all siblings
            for my $target (@pattern_targets) {
                my $target_key = "$makefile\t$target";
                $multi_output_siblings{$target_key} = [@pattern_targets];
            }

            warn "DEBUG: Multi-output pattern rule: @pattern_targets\n" if $ENV{SMAK_DEBUG};
        }

        # Save rule for all targets in the current rule
        for my $target (@current_targets) {
            my $key = "$makefile\t$target";
            my $type = classify_target($target);

            # Skip source control pattern rules if those systems are inactive
            if ($type eq 'pattern') {
                # Check if this is a source control rule that should be discarded
                if (is_inactive_pattern($target)) {
                    warn "DEBUG: Discarding inactive pattern rule: $target\n" if $ENV{SMAK_DEBUG};
                    next;  # Skip this rule entirely
                }
                if (has_source_control_recursion($target)) {
                    warn "DEBUG: Discarding recursive pattern rule: $target\n" if $ENV{SMAK_DEBUG};
                    next;  # Skip this rule entirely
                }
            }

            if ($type eq 'fixed') {
                # Only overwrite if no rule exists or existing rule is empty (GNU make: first rule with commands wins)
                if ($rule_terminal && defined $fixed_rule{$key} && $fixed_rule{$key} =~ /\S/
                    && defined $current_rule && $current_rule =~ /\S/) {
                    # `t:: ...` rules each have their own recipe; they run in turn
                    $fixed_rule{$key} .= $current_rule;
                    push @{$rule_locs{$key}}, @current_rule_locs;
                } elsif (!exists $fixed_rule{$key} || !defined $fixed_rule{$key} || $fixed_rule{$key} !~ /\S/) {
                    $fixed_rule{$key} = $current_rule;
                    $rule_locs{$key} = [@current_rule_locs] if @current_rule_locs;
                    # make lists the prerequisites of the rule with the recipe
                    # first, so $< is its first one (git: `help.o:
                    # command-list.h` before `$(OBJECTS): %.o: %.c ...`; smak
                    # compiled command-list.h). This rule's were appended last.
                    front_recipe_prereqs($key, @current_deps ? @current_deps
                                              : @{$static_prereqs{$key} || []}) if $current_rule =~ /\S/;
                }
            } elsif ($type eq 'pattern') {
                # Pattern rules can have multiple variants (e.g., %.o from %.c, %.cc, %.cpp)
                # Store each variant as a separate entry in the arrays
                # Only add if the rule has commands
                store_pattern_recipe($key, $current_rule);
            } elsif ($type eq 'pseudo') {
                if (!exists $pseudo_rule{$key} || !defined $pseudo_rule{$key} || $pseudo_rule{$key} !~ /\S/) {
                    $pseudo_rule{$key} = $current_rule;
                }
            }
        }

        @current_targets = ();
        @current_deps = ();
        $current_rule = '';
        @current_rule_locs = ();
        $current_type = undef;
    };

    # Conditional stack: each entry is {active => 0/1, seen_else => 0/1}
    # active=1 means we're processing lines in this branch
    # seen_else=1 means we've seen the else for this if
    my @cond_stack = ({active => 1, any_true => 0, seen_else => 0});  # Start with active top level

    my $read_line = make_line_reader($fh);   # $(eval) text is read first
    my $skip_recipe_lines = 0;   # after a rule whose target list is empty
    while (defined(my $line = $read_line->())) {
        chomp $line;
        $parse_line = $reader_line;
        # .RECIPEPREFIX: its first character starts a recipe line, not a tab
        if ((@current_targets || @current_suffix_targets) && defined(my $rp = recipe_prefix())) {
            if ($rp ne "\t" && substr($line, 0, 1) eq $rp) { substr($line, 0, 1) = "\t"; }
            elsif ($rp ne "\t" && $line =~ /^\t/) { $line =~ s/^\t+/ /; }
        }
        check_conditional_syntax($line) unless $line =~ /^\t/ && (@current_targets || @current_suffix_targets);
        my $raw_line = $line;   # as written (leading spaces are stripped below)

        # Handle line continuations.  Outside recipes GNU make turns a
        # backslash-newline and the whitespace around it into one space;
        # recipe lines (leading tab) go to the shell and are joined as before.
        # A tab starts a recipe line only inside a rule context (GNU make);
        # elsewhere (e.g. indented assignments in ifeq blocks) it is make syntax.
        my $is_recipe_line = $line =~ /^\t/ && (@current_targets || @current_suffix_targets);
        # `target: prereqs ; recipe \` continues its inline recipe, the same
        my $inline_recipe_line = !$is_recipe_line && $line =~ /^[^\t=#][^=#]*?[^:=\s]\s*::?(?!=)[^=#]*?;/;
        while ($line =~ /\\$/) {
            $line =~ s/\\$//;
            my $next = $read_line->();
            last unless defined $next;
            chomp $next;
            if (($is_recipe_line || $inline_recipe_line) && !open_make_ref($line)) {
                # make keeps a recipe's backslash-newline for the shell (and
                # its echo), dropping one recipe tab from the next line
                $next =~ s/^\t//;
                $line .= "\x00BSNL\x00$next";
            } elsif ($is_recipe_line) {
                $line .= $next;   # inside $(...): expansion joins it
            } else {
                $line =~ s/\s+$//;
                $next =~ s/^\s+//;
                $line .= " $next";
            }
        }
        # End-of-line comments (outside recipes): `X = a # note` is "a ".
        $line = strip_make_comment($line) unless $is_recipe_line;

        # Multi-line define VAR [:=|=|+=|?=] ... endef  (GNU make canned recipes)
        # Must run BEFORE var-assignment parsing so the following lines aren't
        # misinterpreted as top-level rules/recipes.
        next if !$is_recipe_line && handle_define($line, $read_line, $cond_stack[-1]{active});

        # Handle conditional directives (ifeq, ifdef, ifndef, ifneq, else, endif)
        # These must be processed even when skipping lines
        if ($line =~ /^\s*ifeq\s+(.+)$/) {
            my $args = $1;
            my $result = 0;

            # Parse ifeq: ifeq (arg1,arg2) or ifeq "arg1" "arg2"
            my @parsed = parse_ifeq_args($args);
            # Not expanded inside an inactive branch: make doesn't run
            # $(shell) there (zstd probes `md5` only on Darwin)
            if (@parsed == 2 && $cond_stack[-1]{active}) {
                my ($arg1, $arg2) = @parsed;
                $arg1 = expand_vars($arg1);
                $arg2 = expand_vars($arg2);
                $arg1 =~ s/^\s+|\s+$//g;
                $arg2 =~ s/^\s+|\s+$//g;
                $result = ($arg1 eq $arg2);
                warn "DEBUG: ifeq('$arg1', '$arg2') = $result\n" if $ENV{SMAK_DEBUG};
            }

            my $parent_active = $cond_stack[-1]{active};
            my $active = $parent_active && $result;
            push @cond_stack, {active => $active, any_true => $active, seen_else => 0};
            next;
        }
        elsif ($line =~ /^\s*ifneq\s+(.+)$/) {
            my $args = $1;
            my $result = 0;

            my @parsed = parse_ifeq_args($args);
            # Not expanded inside an inactive branch: make doesn't run
            # $(shell) there (zstd probes `md5` only on Darwin)
            if (@parsed == 2 && $cond_stack[-1]{active}) {
                my ($arg1, $arg2) = @parsed;
                $arg1 = expand_vars($arg1);
                $arg2 = expand_vars($arg2);
                $arg1 =~ s/^\s+|\s+$//g;
                $arg2 =~ s/^\s+|\s+$//g;
                $result = ($arg1 ne $arg2);
                warn "DEBUG: ifneq('$arg1', '$arg2') = $result\n" if $ENV{SMAK_DEBUG};
            }

            # Push new conditional state
            # Active if parent is active AND condition is true
            my $parent_active = $cond_stack[-1]{active};
            my $active = $parent_active && $result;
            push @cond_stack, {active => $active, any_true => $active, seen_else => 0};
            next;
        }
        elsif ($line =~ /^\s*ifdef\s+(\S+)$/) {
            my $var = $1;
            my $result = var_has_value($var);
            warn "DEBUG: ifdef $var => defined=" . (exists $MV{$var} ? "yes" : "no") . ", result=$result\n" if $ENV{SMAK_DEBUG};

            my $parent_active = $cond_stack[-1]{active};
            my $active = $parent_active && $result;
            push @cond_stack, {active => $active, any_true => $active, seen_else => 0};
            next;
        }
        elsif ($line =~ /^\s*ifndef\s+(\S+)$/) {
            my $var = $1;
            my $result = var_has_value($var);
            $result = !$result;  # invert for ifndef
            warn "DEBUG: ifndef $var => defined=" . (exists $MV{$var} ? "yes" : "no") . ", result=$result\n" if $ENV{SMAK_DEBUG};

            my $parent_active = $cond_stack[-1]{active};
            my $active = $parent_active && $result;
            push @cond_stack, {active => $active, any_true => $active, seen_else => 0};
            next;
        }
        elsif ($line =~ /^\s*else\b(.*)$/) {
            my $rest = $1;
            $rest =~ s/^\s+|\s+$//g;
            if (@cond_stack <= 1) {
                warn "Warning: else without matching if in $makefile\n";
                next;
            }
            my $cond = $cond_stack[-1];
            my $parent_active = $cond_stack[-2]{active};

            if ($rest eq '') {
                # Plain "else"
                if ($cond->{seen_else}) {
                    warn "Warning: duplicate else in $makefile\n";
                    next;
                }
                $cond->{seen_else} = 1;
                if ($cond->{any_true}) {
                    $cond->{active} = 0;
                } else {
                    $cond->{active} = $parent_active ? 1 : 0;
                    $cond->{any_true} = $cond->{active};
                }
                warn "DEBUG: else => active now " . $cond->{active} . "\n" if $ENV{SMAK_DEBUG};
            }
            elsif ($rest =~ /^ifeq\s+(.+)$/ || $rest =~ /^ifneq\s+(.+)$/) {
                # "else ifeq (...)" or "else ifneq (...)"
                my $args = $1;
                my $is_neq = ($rest =~ /^ifneq/);
                my $result = 0;
                my @parsed = parse_ifeq_args($args);
                if (@parsed == 2 && $parent_active && !$cond->{any_true}) {
                    my ($arg1, $arg2) = @parsed;
                    $arg1 = expand_vars($arg1);
                    $arg2 = expand_vars($arg2);
                    $arg1 =~ s/^\s+|\s+$//g;
                    $arg2 =~ s/^\s+|\s+$//g;
                    $result = $is_neq ? ($arg1 ne $arg2) : ($arg1 eq $arg2);
                    warn "DEBUG: else " . ($is_neq ? "ifneq" : "ifeq") . "('$arg1', '$arg2') = $result\n" if $ENV{SMAK_DEBUG};
                }
                if ($cond->{any_true}) {
                    $cond->{active} = 0;
                } else {
                    $cond->{active} = $parent_active && $result ? 1 : 0;
                    $cond->{any_true} = $cond->{active};
                }
            }
            elsif ($rest =~ /^ifdef\s+(\S+)$/ || $rest =~ /^ifndef\s+(\S+)$/) {
                # "else ifdef VAR" or "else ifndef VAR"
                my $var = $1;
                my $is_ndef = ($rest =~ /^ifndef/);
                my $result = var_has_value($var);
                $result = !$result if $is_ndef;
                warn "DEBUG: else " . ($is_ndef ? "ifndef" : "ifdef") . " $var = $result\n" if $ENV{SMAK_DEBUG};
                if ($cond->{any_true}) {
                    $cond->{active} = 0;
                } else {
                    $cond->{active} = $parent_active && $result ? 1 : 0;
                    $cond->{any_true} = $cond->{active};
                }
            }
            next;
        }
        elsif ($line =~ /^\s*endif\s*(?:#.*)?$/) {
            if (@cond_stack <= 1) {
                warn "Warning: endif without matching if in $makefile\n";
                next;
            }
            pop @cond_stack;
            warn "DEBUG: endif => stack depth now " . scalar(@cond_stack) . "\n" if $ENV{SMAK_DEBUG};
            next;
        }

        # Skip lines if we're in an inactive conditional branch
        # (make ignores them entirely: a rule line there does not end the
        # current rule, whose recipe may continue after endif - git's
        # `ifdef X / static rule / else / static rule / endif / recipe`)
        unless ($cond_stack[-1]{active}) {
            next;
        }
        if ($skip_recipe_lines) {
            next if $line =~ /^\t/;
            $skip_recipe_lines = 0;
        }

        # A line that is only function calls - $(eval $(call tmpl,...)),
        # $(foreach ...,$(eval ...)), $(info ...) - is expanded for its effects;
        # $(eval) feeds its text back through $read_line.
        if (!$is_recipe_line && is_bare_expansion_line($line)) {
            expand_vars(format_output(transform_make_vars($line)));
            next;
        }

        # Skip comments and empty lines
        # Comments can appear between target line and commands, so skip them always
        if ($line =~ /^\s*#/ || $line =~ /^\s*$/) {
            next;
        }

        # Handle vpath directives
        next if !$is_recipe_line && handle_vpath_line($line);

        # Handle include directives
        if ($line =~ /^-?include\s+(.+?)(?:\s*#.*)?$/) {
            $save_current_rule->();
            my $include_files = $1;
            # Expand variables and functions in the include filename
            $include_files = expand_vars($include_files);

            # Handle multiple includes on one line — and glob-expand any
            # entry containing a shell wildcard (yosys uses
            # `include $(YOSYS_SRC)/frontends/*/Makefile.inc` etc.).
            my @include_entries;
            for my $ent (split /\s+/, $include_files) {
                next if $ent eq '';
                if ($ent =~ /[*?\[]/) {
                    # Resolve relative paths like glob does on-disk
                    my @matches = glob($ent);
                    if (!@matches) {
                        # Also try relative to makefile dir
                        use File::Basename;
                        use File::Spec;
                        my $mf_dir = dirname($makefile);
                        my $rel = File::Spec->catfile($mf_dir, $ent);
                        @matches = grep { -f $_ } glob($rel);
                    } else {
                        @matches = grep { -f $_ } @matches;
                    }
                    push @include_entries, @matches;
                } else {
                    push @include_entries, $ent;
                }
            }

            for my $include_file (@include_entries) {
                # Skip empty entries
                next if $include_file eq '';


                # Determine include path
                my $include_path = $include_file;

                # If not absolute path, try to find the file
                unless ($include_path =~ m{^/}) {
                    use File::Basename;
                    use File::Spec;

                    # First try relative to current working directory
                    if (-f $include_file) {
                        $include_path = $include_file;
                    } else {
                        # Try relative to current Makefile's directory
                        my $makefile_dir = dirname($makefile);
                        my $relative_path = File::Spec->catfile($makefile_dir, $include_file);
                        if (-f $relative_path) {
                            $include_path = $relative_path;
                        } else {
                            # Use the relative path for error reporting even if not found
                            $include_path = $relative_path;
                        }
                    }
                }

                # Parse the included file (ignore if it doesn't exist and line starts with -)
                # (automake's .deps/*.Po change after every compile: a cached
                # parse must notice, or header dependencies are never seen)
                record_parsed_file($include_path);
                if (-f $include_path) {
                    print STDERR "DEBUG: including '$include_path'\n" if $ENV{SMAK_DEBUG};
                    # Save current makefile name
                    my $saved_makefile = $makefile;

                    # Append to MAKEFILE_LIST before parsing
                    if (defined $MV{MAKEFILE_LIST} && $MV{MAKEFILE_LIST} ne '') {
                        $MV{MAKEFILE_LIST} .= " $include_path";
                    } else {
                        $MV{MAKEFILE_LIST} = $include_path;
                    }

                    # Parse included file in-place (variables go into same %MV)
                    parse_included_makefile($include_path);

                    # Restore current makefile name
                    $makefile = $saved_makefile;
                } else {
                    # make remakes a missing makefile that has a rule, then
                    # reads everything again (remake_missing_includes)
                    push @remake_includes, [$include_path, $line =~ /^-include/ ? 1 : 0, $include_file];
                    print STDERR "DEBUG: include not found (may be remade): $include_path\n" if $ENV{SMAK_DEBUG};
                }
            }
            next;
        }

        # Expand $(VAR) prefix in variable names and target names
        # (CMake idiom: $(VERBOSE)MAKESILENT = -s → MAKESILENT = -s)
        # GNU make expands variable references in the LHS of assignments
        # Check cmd_vars first (command-line overrides from recursive make) then MV
        if ($line =~ /^([ ]*)\$\((\w+)\)(.*)$/) {
            my ($ws, $prefix_var, $rest) = ($1, $2, $3);
            my $prefix_val = $cmd_vars{$prefix_var} // $MV{$prefix_var} // '';
            # back in make syntax: the value may be a reference with a colon
            # of its own (`$(OBJS): defs.h` with OBJS = $(SRCS:.c=.o))
            $line = $ws . format_output($prefix_val) . $rest;
        }

        # `export VAR = value` / `export VAR := value` etc.: the directive is
        # noted and dropped, the rest falls through to normal assignment
        # parsing. `export VAR` and `unexport VAR` are complete here.
        my $is_override = 0;
        unless ($is_recipe_line) {
            my $pfx = strip_assignment_prefixes(\$line);
            next if $pfx eq 'skip';
            $is_override = $pfx eq 'override';
        }

        # Variable assignment (may have leading spaces inside conditionals,
        # but NOT tab-prefixed which would be a recipe line)
        if (!$is_recipe_line && $line =~ /^\s*([A-Za-z_.][A-Za-z0-9_.-]*)\s*(:::=|::=|[:?+!]?=)\s*(.*)$/) {
            $save_current_rule->();
            my ($var, $op, $value) = ($1, $2, $3);
            ($op, $value) = normalize_assignment_op($op, $value);
            # -e: the environment's variables (and MAKEFLAGS) beat the makefile's
            next if $switch{e} && !$is_override && (exists $env_vars{$var} || $var eq 'MAKEFLAGS');
            if ($var eq 'MAKEFLAGS') {
                next if $op eq '?=';   # always defined
                # `MAKEFLAGS += -k` appends to the switches, not to the variables
                $MV{MAKEFLAGS} =~ s/ -- .*//s if $op eq '+=' && defined $MV{MAKEFLAGS};
            }
            $makeoverrides_set = 1 if $var eq 'MAKEOVERRIDES';
            apply_override($var, $op) if $is_override;
            # Transform $(VAR) and $X to $MV{VAR} and $MV{X}
            $value = transform_make_vars($value);

            # Handle different assignment operators
            if ($op eq '+=') {
                # Append to existing value (with space separator)
                if (exists $MV{$var} && $MV{$var} ne '') {
                    $MV{$var} .= " $value";
                } else {
                    $MV{$var} = $value;
                }
            } elsif ($op eq ':=') {
                # := is immediate assignment - expand variables before storing
                # Convert $MV{...} back to $(...)  for full expansion
                my $make_syntax = format_output($value);
                # Expand all variables and functions
                my $expanded = expand_vars($make_syntax);
                # Transform back to internal format
                $expanded = transform_make_vars($expanded);
                $MV{$var} = $expanded;
            } elsif ($op eq '?=') {
                # ?= is conditional assignment - only set if not already defined
                unless (var_has_value($var)) {
                    $MV{$var} = $value;
                }
            } else {
                # = operator is simple/lazy assignment (no expansion)
                $MV{$var} = $value;
            }

            update_vpath_var() if $var eq 'VPATH';
            reset_makeflags() if $var eq 'MAKEFLAGS';   # its switches act now

            next;
        }

        # Rule definition (target: dependencies)
        # Only a tab in a rule context starts a recipe line: make reads a
        # line indented with spaces as an ordinary one (verilated.mk's
        # `  $(VM_PREFIX)__ALL.cpp: ...` inside ifneq)
        $line =~ s/^ [ \t]*// unless $is_recipe_line;
        # Note: We can't use a simple regex split on ':' because Make allows colons
        # inside variable references for substitution syntax: $(var:pattern=replacement)
        # So we need to find the rule-separator colon that's NOT inside parentheses
        if ($line =~ /^(\S)/ && $line =~ /:/) {
            # Find the first colon that's outside of $() or ${}
            my $colon_pos = -1;
            my $paren_depth = 0;
            my $brace_depth = 0;
            my $len = length($line);
            for (my $i = 0; $i < $len; $i++) {
                my $char = substr($line, $i, 1);
                if ($char eq '$' && $i + 1 < $len) {
                    my $next = substr($line, $i + 1, 1);
                    if ($next eq '(') {
                        $paren_depth++;
                        $i++;  # Skip the '('
                    } elsif ($next eq '{') {
                        $brace_depth++;
                        $i++;  # Skip the '{'
                    }
                } elsif ($char eq '(' && $paren_depth > 0) {
                    $paren_depth++;
                } elsif ($char eq ')' && $paren_depth > 0) {
                    $paren_depth--;
                } elsif ($char eq '{' && $brace_depth > 0) {
                    $brace_depth++;
                } elsif ($char eq '}' && $brace_depth > 0) {
                    $brace_depth--;
                } elsif ($char eq ':' && $paren_depth == 0 && $brace_depth == 0) {
                    # Found the rule-separator colon
                    $colon_pos = $i;
                    last;
                }
            }

            # A rule whose target list expanded to nothing (`$(EMPTY): ...`,
            # git's $(UNIT_TEST_PROGS)): make ignores it and its recipe;
            # running the recipe's $(call mkdir_p_parent_template) as makefile
            # text printed "mkdir: missing operand"
            if ($colon_pos == 0) {
                $save_current_rule->();
                @current_targets = ();
                @current_suffix_targets = ();
                $current_rule = '';
                @current_rule_locs = ();
                $skip_recipe_lines = 1;
                next;
            }
            # Only proceed if we found a valid colon separator
            if ($colon_pos > 0) {
            $save_current_rule->();

            my $targets_str = substr($line, 0, $colon_pos);
            my $grouped = ($targets_str =~ s/\s*&\s*$//) ? 1 : 0;   # `a b &: x`: one recipe makes all
            my $deps_str = substr($line, $colon_pos + 1);
            $rule_terminal = ($deps_str =~ s/^:(?!=)//) ? 1 : 0;   # `target:: prereqs` (double-colon rule): not a prerequisite ':'
            # `target: prereqs ; recipe` - text after an unquoted ';' is the
            # first recipe line (not for target-specific variable assignments).
            my $inline_recipe;
            ($deps_str, $inline_recipe) = split_inline_recipe($deps_str);

            # Trim whitespace
            $targets_str =~ s/^\s+|\s+$//g;
            $deps_str =~ s/^\s+|\s+$//g;

            # Transform $(VAR) and $X to $MV{VAR} and $MV{X} in both targets and dependencies
            $targets_str = transform_make_vars($targets_str);
            $deps_str = transform_make_vars($deps_str);

            # Expand variables in target names immediately so rules are stored under expanded names
            # This ensures lookups work correctly (e.g., bin/nvc$(EXEEXT) -> bin/nvc when EXEEXT is empty)
            # Check cmd_vars first (command-line overrides from recursive make) then MV
            while ($targets_str =~ /\$MV\{([^}]+)\}/) {
                my $var = $1;
                my $val = mv_ref_value($var, 1);
                $targets_str =~ s/\$MV\{\Q$var\E\}/$val/;
            }
            # Fully expand any remaining function calls like $(shell ...)
            # This is needed for targets like $(copts_conf) which depend on $(shell ...)
            if ($targets_str =~ /\$\(/) {
                $targets_str = expand_vars($targets_str);
            }

            # Check for target-specific variable assignment
            # Syntax: target: VAR op value (where op is =, :=, +=, ?=)
            # Distinguished from dependency lines by the assignment operator
            # after a variable name. E.g., "ghdl_mcode: GRT_FLAGS+=-DWITH_GNAT_RUN_TIME"
            if (my $tsv = parse_target_var($deps_str)) {
                # Store for each target (expanded names)
                my ($tsv_var, $tsv_op, $tsv_value) = @{$tsv}{qw(var op value)};
                my @targets = split /\s+/, $targets_str;
                for my $target (grep { $_ ne '' } @targets) {
                    my $tsv_key = "$makefile\t$target";
                    push @{$target_specific_vars{$tsv_key}}, { %$tsv, seq => ++$pattern_seq };
                    warn "DEBUG: Target-specific variable: $target: $tsv_var $tsv_op $tsv_value\n" if $ENV{SMAK_DEBUG};
                }
                next;
            }

            # Handle order-only prerequisites (after |)
            # Syntax: target: normal-prereqs | order-only-prereqs
            my @deps;
            my @order_only_deps;
            # GNU make expands prerequisite lists when it reads the rule, with
            # the global values (not target-specific ones, and later
            # assignments don't count): lz4 names object directories by
            # $(shell ... $(CPPFLAGS) | md5sum) in a prerequisite.
            if ($deps_str =~ /\$/) {
                while ($deps_str =~ /\$MV\{([^}]+)\}/) {
                    my $var = $1;
                    my $val = mv_ref_value($var, 1);
                    $deps_str =~ s/\$MV\{\Q$var\E\}/$val/;
                }
                $deps_str = expand_vars($deps_str) if $deps_str =~ /\$[({]/;
            }
            if ($targets_str !~ /\S/) {
                # `$(EMPTY): ...` (git: $(UNIT_TEST_PROGS) with no unit tests):
                # make ignores the rule and its recipe; running the recipe's
                # $(call mkdir_p_parent_template) as makefile text printed
                # "mkdir: missing operand"
                $save_current_rule->();
                @current_targets = ();
                @current_suffix_targets = ();
                $current_rule = '';
                @current_rule_locs = ();
                $skip_recipe_lines = 1;
                next;
            }
            if (my @static = static_pattern_lines($targets_str, $deps_str, $inline_recipe)) {
                push @eval_lines, @static;
                next;
            }
            my $bar_pos = toplevel_index($deps_str, '|');   # order-only | outside $(...)
            if (defined $bar_pos && $deps_str =~ /^(.{$bar_pos})\|\s*(.*)$/s) {
                # Has order-only prerequisites
                my $normal_deps_str = $1;
                my $order_only_str = $2;
                @deps = split_make_words($normal_deps_str);
                @order_only_deps = split_make_words($order_only_str);
                print STDERR "DEBUG parse: Found order-only deps for '$targets_str': " . join(", ", @order_only_deps) . "\n" if $ENV{SMAK_DEBUG};
            } else {
                # No order-only prerequisites
                @deps = split_make_words($deps_str);
            }
            @deps = glob_prereqs(grep { $_ ne '' } @deps);
            @order_only_deps = glob_prereqs(grep { $_ ne '' } @order_only_deps);
            # $$ is a literal $ in names; after .SECONDEXPANSION: the
            # prerequisites of an explicit rule are expanded again later
            # (apply_second_expansion), so keep their text
            $second_expansion = 1 if $targets_str =~ /(?:^|\s)\.SECONDEXPANSION(?:\s|$)/;
            my $se_text;
            if ($second_expansion && $deps_str =~ /\x00DOLLAR\x00/) {
                $parse_side_effects = 1;   # not cached
                if ($targets_str =~ /%/) {
                    # a pattern rule's: expanded when the rule is tried
                    @deps = ("\x01SE\x01$deps_str"); @order_only_deps = ();
                } else {
                    $se_text = $deps_str;
                    @deps = (); @order_only_deps = ();
                }
            }
            s/\x00DOLLAR\x00/\$/g for grep { !/^\x01SE\x01/ } @deps, @order_only_deps;

            # Handle multiple targets (e.g., "target1 target2: deps")
            # Make creates the same rule for each target
            my @targets = split /\s+/, $targets_str;
            @targets = grep { $_ ne '' } @targets;
            s/\x00DOLLAR\x00/\$/g for @targets;

            # Handle .SUFFIXES: directive
            if ($targets_str eq '.SUFFIXES') {
                # Replace suffix list with the specified suffixes
                @suffixes = @deps;
                # Remove $MV{} wrappers from suffixes since they're literal strings
                @suffixes = map {
                    my $s = $_;
                    $s =~ s/\$MV\{([^}]+)\}/$1/g;  # Strip $MV{} wrapper
                    $s;
                } @suffixes;
                warn "DEBUG: .SUFFIXES set to: " . join(' ', @suffixes) . "\n" if $ENV{SMAK_DEBUG};
                # Continue processing to store in pseudo_deps as normal
            }

            # Check for suffix rules and handle them specially
            # A suffix rule looks like .source.target: (e.g., .c.o:)
            # Store it separately to avoid pattern rule collision
            my @suffix_targets = ();
            my @non_suffix_targets = ();
            for my $target (@targets) {
                if ($target =~ /^(\.[^.]+)(\.[^.]+)$/) {
                    my ($source_suffix, $target_suffix) = ($1, $2);
                    # Check if both suffixes are in the suffix list
                    my $has_source = grep { $_ eq $source_suffix } @suffixes;
                    my $has_target = grep { $_ eq $target_suffix } @suffixes;
                    if (@suffixes && $has_source && $has_target) {
                        # This is a suffix rule
                        push @suffix_targets, $target;
                        my $suffix_key = "$makefile\t$source_suffix\t$target_suffix";
                        # Store dependencies (usually empty for suffix rules)
                        $suffix_deps{$suffix_key} = [@deps];
                        warn "DEBUG: Found suffix rule $target ($source_suffix -> $target_suffix)\n" if $ENV{SMAK_DEBUG};
                    } else {
                        push @non_suffix_targets, $target;
                    }
                } else {
                    push @non_suffix_targets, $target;
                }
            }

            # Store all targets for rule accumulation
            @current_targets = @non_suffix_targets;  # Only non-suffix targets go to normal processing
            @current_suffix_targets = @suffix_targets;  # Track suffix targets separately
            @current_deps = @deps;  # Store dependencies for multi-output detection
            $current_type = classify_target($current_targets[0]) if @current_targets;
            $current_rule = defined $inline_recipe ? transform_make_vars($inline_recipe) . "\n" : '';
            @current_rule_locs = defined $inline_recipe ? ("$parse_file:$parse_line") : ();

            # For pattern rules, check if ALL dependencies would be filtered
            # If so, discard the entire rule by clearing @current_targets
            if ($current_type && $current_type eq 'pattern' && @deps) {
                my $all_deps_filtered = 1;
                for my $dep (@deps) {
                    if (!should_filter_dependency($dep)) {
                        $all_deps_filtered = 0;
                        last;
                    }
                }

                if ($all_deps_filtered) {
                    warn "DEBUG: Discarding pattern rule with all filtered dependencies: @targets\n" if $ENV{SMAK_DEBUG};
                    @current_targets = ();  # Clear to prevent rule from being saved
                    next;  # Skip dependency storage
                }
            }

            # Store dependencies for all targets
            for my $target (@targets) {
                my $key = "$makefile\t$target";
                my $type = classify_target($target);

                # Skip storing dependencies for inactive pattern rules
                if ($type eq 'pattern') {
                    if (is_inactive_pattern($target)) {
                        warn "DEBUG: Skipping dependencies for inactive pattern: $target\n" if $ENV{SMAK_DEBUG};
                        next;
                    }
                    if (has_source_control_recursion($target)) {
                        warn "DEBUG: Skipping dependencies for recursive pattern: $target\n" if $ENV{SMAK_DEBUG};
                        next;
                    }
                }

                if ($type eq 'fixed') {
                    # Append dependencies if target already exists (like gmake)
                    if (exists $fixed_deps{$key}) {
                        push @{$fixed_deps{$key}}, @deps;
                    } else {
                        $fixed_deps{$key} = [@deps];   # a copy: targets of one rule line must not share it
                    }
                    $grouped_siblings{$key} = [@targets] if $grouped && @targets > 1;
                    if (defined $se_text) {
                        push @se_key_order, $key unless grep { /^\x01SE\x01/ } @{$fixed_deps{$key}};
                        push @{$fixed_deps{$key}}, "\x01SE\x01$se_text";
                    }
                    # Store order-only prerequisites
                    if (@order_only_deps) {
                        if (exists $fixed_order_only{$key}) {
                            push @{$fixed_order_only{$key}}, @order_only_deps;
                        } else {
                            $fixed_order_only{$key} = [@order_only_deps];
                        }
                        print STDERR "DEBUG parse: Stored fixed order-only for '$key': " . join(", ", @{$fixed_order_only{$key}}) . "\n" if $ENV{SMAK_DEBUG};
                    }
                } elsif ($type eq 'pattern') {
                    # Pattern rules can have multiple variants with different dependencies
                    # Store each variant's dependencies as a separate arrayref
                    # Initialize arrays if this is the first pattern rule for this target
                    $pattern_deps{$key} = [] unless exists $pattern_deps{$key};
                    $pattern_order_only{$key} = [] unless exists $pattern_order_only{$key};
                    # Append this variant's dependencies
                    push @{$pattern_deps{$key}}, [@deps];
                    push @{$pattern_order_only{$key}}, [@order_only_deps];
                    push @{$pattern_meta{$key}}, (++$pattern_seq) . " $rule_terminal";
                    warn "DEBUG: Added pattern deps variant for $key (now have " . scalar(@{$pattern_deps{$key}}) . " variants)\n" if $ENV{SMAK_DEBUG};
                } elsif ($type eq 'pseudo') {
                    # Append dependencies if target already exists (like gmake)
                    if (exists $pseudo_deps{$key}) {
                        push @{$pseudo_deps{$key}}, @deps;
                    } else {
                        $pseudo_deps{$key} = [@deps];
                    }
                    # Store order-only prerequisites
                    if (@order_only_deps) {
                        if (exists $pseudo_order_only{$key}) {
                            push @{$pseudo_order_only{$key}}, @order_only_deps;
                        } else {
                            $pseudo_order_only{$key} = [@order_only_deps];
                        }
                    }
                }

                # Set default target to first non-pseudo, non-pattern target (like gmake)
                # .PHONY targets ARE valid default targets (matching GNU make behavior)
                if (!defined $default_target && $type ne 'pseudo' && $type ne 'pattern') {
                    # Skip targets with unexpanded variables like $(VERBOSE).SILENT
                    # (a lone $ is a literal one, from $$)
                    if ($target =~ /\$(?:MV\{|[({])/) {
                        warn "DEBUG: Skipping target with variable: '$target'\n" if $ENV{SMAK_DEBUG};
                        next;
                    }
                    # Skip special targets like .SILENT, .SUFFIXES, etc.
                    if ($target =~ /^\./) {
                        warn "DEBUG: Skipping special target: '$target'\n" if $ENV{SMAK_DEBUG};
                        next;
                    }

                    $default_target = $target;
                    warn "DEBUG: Setting default target to: '$target'\n" if $ENV{SMAK_DEBUG};
                }
            }

            next;
            }  # end if ($colon_pos > 0)
        }

        # Rule command (starts with tab)
        if ($line =~ /^\t(.*)$/ && (@current_targets || @current_suffix_targets)) {
            my $cmd = $1;

            # Handle line continuations for command lines
            while ($cmd =~ /\\$/) {
                $cmd =~ s/\\$/ /;  # Replace backslash with space
                my $next = $read_line->();
                last unless defined $next;
                chomp $next;
                $next =~ s/^\s+//;  # Remove leading whitespace from continuation line
                $cmd .= $next;
            }

            # Transform $(VAR) and $X to $MV{VAR} and $MV{X}
            $cmd = transform_make_vars($cmd);
            $current_rule .= "$cmd\n";
            push @current_rule_locs, "$parse_file:$parse_line";
            next;
        }

        # A line that is no rule, assignment or directive: make stops with
        # "missing separator" unless it expands to nothing
        check_missing_separator($line, scalar(@current_targets), $raw_line);

        # If we get here with a current target, save it
        $save_current_rule->() if @current_targets;
    }

    # Save the last rule if any
    $save_current_rule->();

    # make reads several -f makefiles one after another, as one
    for my $extra (@extra_makefiles) {
        record_parsed_file($extra);
        $parse_side_effects = 1;   # the cache knows only the first one
        $MV{MAKEFILE_LIST} .= " $extra";
        my $saved_makefile = $makefile;
        parse_included_makefile($extra);
        $makefile = $saved_makefile;
    }

    apply_second_expansion() if $second_expansion;

    # Add built-in pattern rules for compilation if not already defined (like GNU make)
    # Multiple rules can now be defined for the same target pattern
    {
        my $target_pattern = "%.o";
        my $key = "$makefile\t$target_pattern";

        # Define built-in rules in priority order (C first, then C++)
        my @builtin_variants = (
            {dep => "%.c",   command => "\$(CC) \$(CFLAGS) \$(CPPFLAGS) \$(TARGET_ARCH) -c -o \$@ \$<"},
            {dep => "%.cc",  command => "\$(CXX) \$(CXXFLAGS) \$(CPPFLAGS) \$(TARGET_ARCH) -c -o \$@ \$<"},
            {dep => "%.cpp", command => "\$(CXX) \$(CXXFLAGS) \$(CPPFLAGS) \$(TARGET_ARCH) -c -o \$@ \$<"},
            {dep => "%.C",   command => "\$(CXX) \$(CXXFLAGS) \$(CPPFLAGS) \$(TARGET_ARCH) -c -o \$@ \$<"},
        );

        # After the makefile's own rules (make tries those first); not
        # with -r, not one the makefile cancelled or defined itself
        unless ($switch{r}) {
            $pattern_rule{$key} //= [];
            $pattern_deps{$key} //= [];
            $pattern_order_only{$key} //= [];
            my %have = map { join("\0", @$_) => 1 } grep { ref($_) eq 'ARRAY' } @{$pattern_deps{$key}};

            for my $variant (@builtin_variants) {
                next if $have{$variant->{dep}} || $pattern_cancelled{"$key\t$variant->{dep}"};
                $#{$pattern_rule{$key}} = $#{$pattern_deps{$key}};   # aligned
                my $command = transform_make_vars($variant->{command});
                push @{$pattern_rule{$key}}, $command;
                push @{$pattern_deps{$key}}, [$variant->{dep}];
                push @{$pattern_order_only{$key}}, [];
                warn "DEBUG: Added built-in pattern rule: $target_pattern: $variant->{dep}\n" if $ENV{SMAK_DEBUG};
            }
        }
    }

    close($fh);

    # Save state to cache after successful parse
    save_state_cache($makefile_path);
    apply_exports();
}

# Record a makefile read by this parse for cache validation; a missing
# (-include) file is recorded too, so the cache is dropped once it appears.
sub record_parsed_file {
    my ($path) = @_;
    my $abs = Cwd::abs_path($path) || $path;
    my @st = Time::HiRes::stat($path);
    $parsed_file_mtimes{$abs} = @st ? [sprintf('%.6f', $st[9]), $st[7]] : [-1, -1];
}

sub parse_included_makefile {
    my ($include_path) = @_;

    # Parse an included Makefile without resetting global state
    # Variables and rules are added to the existing %MV, %fixed_deps, etc.

    open(my $fh, '<', $include_path) or do {
        warn "Warning: Cannot open included file $include_path: $!\n";
        return;
    };

    # Temporarily update $makefile (relative includes, MAKEFILE_LIST).
    # Rules are keyed by the makefile the parse started from, also for a
    # file included by an included file (test_regress/Makefile_obj ->
    # Vtop.mk -> verilated.mk): $makefile is the parent include's path there.
    my $saved_makefile = $makefile;
    my $key_makefile = $include_key_makefile // $makefile;
    local $include_key_makefile = $key_makefile;
    $makefile = $include_path;
    local $parse_file = $include_path;
    local ($parse_line, $reader_line) = (0, 0);

    my @current_targets;  # Array to handle multiple targets
    my $current_rule = '';
    my @current_rule_locs;
    my $current_type;
    my @current_deps;  # Track current dependencies for multi-output detection
    my @current_suffix_targets;  # Track suffix rule targets separately

    my $save_current_rule = sub {
        # Save suffix rules first
        for my $suffix_target (@current_suffix_targets) {
            if ($suffix_target =~ /^(\.[^.]+)(\.[^.]+)$/) {
                my ($source_suffix, $target_suffix) = ($1, $2);
                my $suffix_key = "$key_makefile\t$source_suffix\t$target_suffix";
                $suffix_rule{$suffix_key} = $current_rule;
                warn "DEBUG: Saved suffix rule $suffix_target (from include): " . substr($current_rule, 0, 50) . "...\n" if $ENV{SMAK_DEBUG};
            }
        }

        return unless @current_targets;
        $recipe_locs_by_text{$current_rule} //= [@current_rule_locs]
            if @current_rule_locs && $current_rule =~ /\S/;

        # Detect multi-output pattern rules (same as in main parse_makefile)
        my @pattern_targets = grep { classify_target($_) eq 'pattern' } @current_targets;
        if (@pattern_targets > 1) {
            my $prereqs_key = join(',', @current_deps);
            my $group_key = "$key_makefile\t$prereqs_key\t$current_rule";

            $multi_output_groups{$group_key} = [@pattern_targets];

            for my $target (@pattern_targets) {
                my $target_key = "$key_makefile\t$target";
                $multi_output_siblings{$target_key} = [@pattern_targets];
            }

            warn "DEBUG: Multi-output pattern rule in included file: @pattern_targets\n" if $ENV{SMAK_DEBUG};
        }

        # Save rule for all targets in the current rule
        for my $target (@current_targets) {
            my $key = "$key_makefile\t$target";  # Use original makefile for keys
            my $type = classify_target($target);

            if ($type eq 'fixed') {
                # Only overwrite if no rule exists or existing rule is empty (GNU make: first rule with commands wins)
                if ($rule_terminal && defined $fixed_rule{$key} && $fixed_rule{$key} =~ /\S/
                    && defined $current_rule && $current_rule =~ /\S/) {
                    # `t:: ...` rules each have their own recipe; they run in turn
                    $fixed_rule{$key} .= $current_rule;
                    push @{$rule_locs{$key}}, @current_rule_locs;
                } elsif (!exists $fixed_rule{$key} || !defined $fixed_rule{$key} || $fixed_rule{$key} !~ /\S/) {
                    $fixed_rule{$key} = $current_rule;
                    $rule_locs{$key} = [@current_rule_locs] if @current_rule_locs;
                    # make lists the prerequisites of the rule with the recipe
                    # first, so $< is its first one (git: `help.o:
                    # command-list.h` before `$(OBJECTS): %.o: %.c ...`; smak
                    # compiled command-list.h). This rule's were appended last.
                    front_recipe_prereqs($key, @current_deps ? @current_deps
                                              : @{$static_prereqs{$key} || []}) if $current_rule =~ /\S/;
                }
            } elsif ($type eq 'pattern') {
                # Pattern rules can have multiple variants (e.g., %.o from %.c, %.cc, %.cpp)
                # Only add if the rule has commands
                store_pattern_recipe($key, $current_rule);
            } elsif ($type eq 'pseudo') {
                if (!exists $pseudo_rule{$key} || !defined $pseudo_rule{$key} || $pseudo_rule{$key} !~ /\S/) {
                    $pseudo_rule{$key} = $current_rule;
                }
            }
        }

        @current_targets = ();
        @current_deps = ();
        $current_rule = '';
        @current_rule_locs = ();
        $current_type = undef;
    };

    # Conditional stack for included files
    my @cond_stack = ({active => 1, seen_else => 0});

    my $read_line = make_line_reader($fh);   # $(eval) text is read first
    my $skip_recipe_lines = 0;   # after a rule whose target list is empty
    while (defined(my $line = $read_line->())) {
        chomp $line;
        $parse_line = $reader_line;
        # .RECIPEPREFIX: its first character starts a recipe line, not a tab
        if ((@current_targets || @current_suffix_targets) && defined(my $rp = recipe_prefix())) {
            if ($rp ne "\t" && substr($line, 0, 1) eq $rp) { substr($line, 0, 1) = "\t"; }
            elsif ($rp ne "\t" && $line =~ /^\t/) { $line =~ s/^\t+/ /; }
        }
        check_conditional_syntax($line) unless $line =~ /^\t/ && (@current_targets || @current_suffix_targets);
        my $raw_line = $line;   # as written (leading spaces are stripped below)

        # Handle line continuations.  Outside recipes GNU make turns a
        # backslash-newline and the whitespace around it into one space;
        # recipe lines (leading tab) go to the shell and are joined as before.
        # A tab starts a recipe line only inside a rule context (GNU make);
        # elsewhere (e.g. indented assignments in ifeq blocks) it is make syntax.
        my $is_recipe_line = $line =~ /^\t/ && (@current_targets || @current_suffix_targets);
        # `target: prereqs ; recipe \` continues its inline recipe, the same
        my $inline_recipe_line = !$is_recipe_line && $line =~ /^[^\t=#][^=#]*?[^:=\s]\s*::?(?!=)[^=#]*?;/;
        while ($line =~ /\\$/) {
            $line =~ s/\\$//;
            my $next = $read_line->();
            last unless defined $next;
            chomp $next;
            if (($is_recipe_line || $inline_recipe_line) && !open_make_ref($line)) {
                # make keeps a recipe's backslash-newline for the shell (and
                # its echo), dropping one recipe tab from the next line
                $next =~ s/^\t//;
                $line .= "\x00BSNL\x00$next";
            } elsif ($is_recipe_line) {
                $line .= $next;   # inside $(...): expansion joins it
            } else {
                $line =~ s/\s+$//;
                $next =~ s/^\s+//;
                $line .= " $next";
            }
        }
        # End-of-line comments (outside recipes): `X = a # note` is "a ".
        $line = strip_make_comment($line) unless $is_recipe_line;

        next if !$is_recipe_line && handle_define($line, $read_line, $cond_stack[-1]{active});

        # Handle conditional directives (same as in parse_makefile)
        if ($line =~ /^\s*ifeq\s+(.+)$/ || $line =~ /^\s*ifneq\s+(.+)$/) {
            my $args = $1;  # Capture $1 BEFORE doing another regex match
            my $is_ifeq = ($line =~ /ifeq/);
            my $result = 0;

            my @parsed = parse_ifeq_args($args);
            # Not expanded inside an inactive branch: make doesn't run
            # $(shell) there (zstd probes `md5` only on Darwin)
            if (@parsed == 2 && $cond_stack[-1]{active}) {
                my ($arg1, $arg2) = @parsed;
                $arg1 = expand_vars($arg1);
                $arg2 = expand_vars($arg2);
                $arg1 =~ s/^\s+|\s+$//g;
                $arg2 =~ s/^\s+|\s+$//g;
                $result = ($arg1 eq $arg2);
                $result = !$result if !$is_ifeq;
                warn "DEBUG(include): $line => $is_ifeq('$arg1', '$arg2') = $result\n" if $ENV{SMAK_DEBUG};
            }

            my $parent_active = $cond_stack[-1]{active};
            my $active = $parent_active && $result;
            push @cond_stack, {active => $active, any_true => $active, seen_else => 0};
            next;
        }
        elsif ($line =~ /^\s*ifdef\s+(\S+)$/ || $line =~ /^\s*ifndef\s+(\S+)$/) {
            my $var = $1;  # Capture $1 BEFORE doing another regex match
            my $is_ifdef = ($line =~ /ifdef/);
            my $result = var_has_value($var);
            $result = !$result if !$is_ifdef;
            warn "DEBUG(include): $line => $var defined=" . (exists $MV{$var} ? "yes" : "no") . ", result=$result\n" if $ENV{SMAK_DEBUG};

            my $parent_active = $cond_stack[-1]{active};
            my $active = $parent_active && $result;
            push @cond_stack, {active => $active, any_true => $active, seen_else => 0};
            next;
        }
        elsif ($line =~ /^\s*else\b(.*)$/) {
            my $rest = $1;
            $rest =~ s/^\s+|\s+$//g;
            if (@cond_stack <= 1) {
                warn "Warning: else without matching if in $include_path\n";
                next;
            }
            my $cond = $cond_stack[-1];
            my $parent_active = $cond_stack[-2]{active};

            if ($rest eq '') {
                # Plain "else"
                if ($cond->{seen_else}) {
                    warn "Warning: duplicate else in $include_path\n";
                    next;
                }
                $cond->{seen_else} = 1;
                if ($cond->{any_true}) {
                    $cond->{active} = 0;
                } else {
                    $cond->{active} = $parent_active ? 1 : 0;
                    $cond->{any_true} = $cond->{active};
                }
            }
            elsif ($rest =~ /^ifeq\s+(.+)$/ || $rest =~ /^ifneq\s+(.+)$/) {
                my $args = $1;
                my $is_neq = ($rest =~ /^ifneq/);
                my $result = 0;
                my @parsed = parse_ifeq_args($args);
                if (@parsed == 2 && $parent_active && !$cond->{any_true}) {
                    my ($arg1, $arg2) = @parsed;
                    $arg1 = expand_vars($arg1);
                    $arg2 = expand_vars($arg2);
                    $arg1 =~ s/^\s+|\s+$//g;
                    $arg2 =~ s/^\s+|\s+$//g;
                    $result = $is_neq ? ($arg1 ne $arg2) : ($arg1 eq $arg2);
                    warn "DEBUG(include): else " . ($is_neq ? "ifneq" : "ifeq") . "('$arg1', '$arg2') = $result\n" if $ENV{SMAK_DEBUG};
                }
                if ($cond->{any_true}) {
                    $cond->{active} = 0;
                } else {
                    $cond->{active} = $parent_active && $result ? 1 : 0;
                    $cond->{any_true} = $cond->{active};
                }
            }
            elsif ($rest =~ /^ifdef\s+(\S+)$/ || $rest =~ /^ifndef\s+(\S+)$/) {
                my $var = $1;
                my $is_ndef = ($rest =~ /^ifndef/);
                my $result = var_has_value($var);
                $result = !$result if $is_ndef;
                if ($cond->{any_true}) {
                    $cond->{active} = 0;
                } else {
                    $cond->{active} = $parent_active && $result ? 1 : 0;
                    $cond->{any_true} = $cond->{active};
                }
            }
            warn "DEBUG(include): else => active now " . $cond->{active} . "\n" if $ENV{SMAK_DEBUG};
            next;
        }
        elsif ($line =~ /^\s*endif\s*(?:#.*)?$/) {
            if (@cond_stack <= 1) {
                warn "Warning: endif without matching if in $include_path\n";
                next;
            }
            pop @cond_stack;
            warn "DEBUG(include): endif => stack depth now " . scalar(@cond_stack) . "\n" if $ENV{SMAK_DEBUG};
            next;
        }

        # Skip lines if in inactive conditional branch (entirely, as make:
        # see parse_makefile)
        unless ($cond_stack[-1]{active}) {
            next;
        }
        if ($skip_recipe_lines) {
            next if $line =~ /^\t/;
            $skip_recipe_lines = 0;
        }

        # A line that is only function calls - $(eval $(call tmpl,...)),
        # $(foreach ...,$(eval ...)), $(info ...) - is expanded for its effects;
        # $(eval) feeds its text back through $read_line.
        if (!$is_recipe_line && is_bare_expansion_line($line)) {
            expand_vars(format_output(transform_make_vars($line)));
            next;
        }

        # Skip comments and empty lines
        if (!@current_targets && ($line =~ /^\s*#/ || $line =~ /^\s*$/)) {
            next;
        }

        next if !$is_recipe_line && handle_vpath_line($line);

        # Handle include directives (nested includes)
        if ($line =~ /^-?include\s+(.+?)(?:\s*#.*)?$/) {
            $save_current_rule->();
            my $include_files = $1;
            # Expand variables and functions in the include filename
            $include_files = expand_vars($include_files);

            # Handle multiple includes on one line
            for my $include_file (split /\s+/, $include_files) {
                # Skip empty entries
                next if $include_file eq '';

                # Determine include path
                my $nested_include_path = $include_file;

                # If not absolute path, try to find the file
                unless ($nested_include_path =~ m{^/}) {
                    use File::Basename;
                    use File::Spec;

                    # First try relative to current working directory
                    if (-f $include_file) {
                        $nested_include_path = $include_file;
                    } else {
                        # Try relative to current Makefile's directory
                        my $makefile_dir = dirname($makefile);
                        my $relative_path = File::Spec->catfile($makefile_dir, $include_file);
                        if (-f $relative_path) {
                            $nested_include_path = $relative_path;
                        } else {
                            # Use the relative path for error reporting even if not found
                            $nested_include_path = $relative_path;
                        }
                    }
                }

                # Parse the included file (ignore if it doesn't exist and line starts with -)
                record_parsed_file($nested_include_path);
                if (-f $nested_include_path) {
                    print STDERR "DEBUG: including '$nested_include_path' (nested)\n" if $ENV{SMAK_DEBUG};
                    # Recursively parse the nested included file
                    parse_included_makefile($nested_include_path);
                } else {
                    push @remake_includes, [$nested_include_path, $line =~ /^-include/ ? 1 : 0, $include_file];
                    print STDERR "DEBUG: include not found (may be remade): $nested_include_path\n" if $ENV{SMAK_DEBUG};
                }
            }
            next;
        }

        # Expand $(VAR) prefix in variable names and target names
        # (CMake idiom: $(VERBOSE)MAKESILENT = -s → MAKESILENT = -s)
        if ($line =~ /^([ ]*)\$\((\w+)\)(.*)$/) {
            my ($ws, $prefix_var, $rest) = ($1, $2, $3);
            # command-line variables first, as in parse_makefile (Verilator's
            # Makefile_obj: `include $(VM_PREFIX).mk` with VM_PREFIX=... given)
            my $prefix_val = $cmd_vars{$prefix_var} // $MV{$prefix_var} // '';
            $line = $ws . format_output($prefix_val) . $rest;
        }

        my $is_override = 0;
        unless ($is_recipe_line) {
            my $pfx = strip_assignment_prefixes(\$line);
            next if $pfx eq 'skip';
            $is_override = $pfx eq 'override';
        }

        # Variable assignment (may have leading spaces inside conditionals,
        # but NOT tab-prefixed which would be a recipe line)
        if (!$is_recipe_line && $line =~ /^\s*([A-Za-z_.][A-Za-z0-9_.-]*)\s*(:::=|::=|[:?+!]?=)\s*(.*)$/) {
            $save_current_rule->();
            my ($var, $op, $value) = ($1, $2, $3);
            ($op, $value) = normalize_assignment_op($op, $value);
            # -e: the environment's variables (and MAKEFLAGS) beat the makefile's
            next if $switch{e} && !$is_override && (exists $env_vars{$var} || $var eq 'MAKEFLAGS');
            if ($var eq 'MAKEFLAGS') {
                next if $op eq '?=';   # always defined
                # `MAKEFLAGS += -k` appends to the switches, not to the variables
                $MV{MAKEFLAGS} =~ s/ -- .*//s if $op eq '+=' && defined $MV{MAKEFLAGS};
            }
            $makeoverrides_set = 1 if $var eq 'MAKEOVERRIDES';
            apply_override($var, $op) if $is_override;
            $value = transform_make_vars($value);

            # Handle different assignment operators
            if ($op eq '+=') {
                # Append to existing value (with space separator)
                if (exists $MV{$var} && $MV{$var} ne '') {
                    $MV{$var} .= " $value";
                } else {
                    $MV{$var} = $value;
                }
            } elsif ($op eq ':=') {
                # := is immediate assignment - expand variables before storing
                # Convert $MV{...} back to $(...)  for full expansion
                my $make_syntax = format_output($value);
                # Expand all variables and functions
                my $expanded = expand_vars($make_syntax);
                # Transform back to internal format
                $expanded = transform_make_vars($expanded);
                $MV{$var} = $expanded;
            } elsif ($op eq '?=') {
                # ?= is conditional assignment - only set if not already defined
                unless (var_has_value($var)) {
                    $MV{$var} = $value;
                }
            } else {
                # = operator is simple/lazy assignment (no expansion)
                $MV{$var} = $value;
            }
            # verilated.mk sets VPATH (`VPATH += $(VERILATOR_ROOT)/include`)
            update_vpath_var() if $var eq 'VPATH';
            reset_makeflags() if $var eq 'MAKEFLAGS';   # its switches act now
            next;
        }

        # Rule definition (included files might have rules too)
        # Only a tab in a rule context starts a recipe line: make reads a
        # line indented with spaces as an ordinary one (verilated.mk's
        # `  $(VM_PREFIX)__ALL.cpp: ...` inside ifneq)
        $line =~ s/^ [ \t]*// unless $is_recipe_line;
        # Note: We can't use a simple regex split on ':' because Make allows colons
        # inside variable references for substitution syntax: $(var:pattern=replacement)
        # So we need to find the rule-separator colon that's NOT inside parentheses
        if ($line =~ /^(\S)/ && $line =~ /:/) {
            # Find the first colon that's outside of $() or ${}
            my $colon_pos = -1;
            my $paren_depth = 0;
            my $brace_depth = 0;
            my $len = length($line);
            for (my $i = 0; $i < $len; $i++) {
                my $char = substr($line, $i, 1);
                if ($char eq '$' && $i + 1 < $len) {
                    my $next = substr($line, $i + 1, 1);
                    if ($next eq '(') {
                        $paren_depth++;
                        $i++;  # Skip the '('
                    } elsif ($next eq '{') {
                        $brace_depth++;
                        $i++;  # Skip the '{'
                    }
                } elsif ($char eq '(' && $paren_depth > 0) {
                    $paren_depth++;
                } elsif ($char eq ')' && $paren_depth > 0) {
                    $paren_depth--;
                } elsif ($char eq '{' && $brace_depth > 0) {
                    $brace_depth++;
                } elsif ($char eq '}' && $brace_depth > 0) {
                    $brace_depth--;
                } elsif ($char eq ':' && $paren_depth == 0 && $brace_depth == 0) {
                    # Found the rule-separator colon
                    $colon_pos = $i;
                    last;
                }
            }

            # A rule whose target list expanded to nothing (`$(EMPTY): ...`,
            # git's $(UNIT_TEST_PROGS)): make ignores it and its recipe;
            # running the recipe's $(call mkdir_p_parent_template) as makefile
            # text printed "mkdir: missing operand"
            if ($colon_pos == 0) {
                $save_current_rule->();
                @current_targets = ();
                @current_suffix_targets = ();
                $current_rule = '';
                @current_rule_locs = ();
                $skip_recipe_lines = 1;
                next;
            }
            # Only proceed if we found a valid colon separator
            if ($colon_pos > 0) {
            $save_current_rule->();

            my $targets_str = substr($line, 0, $colon_pos);
            my $grouped = ($targets_str =~ s/\s*&\s*$//) ? 1 : 0;   # `a b &: x`: one recipe makes all
            my $deps_str = substr($line, $colon_pos + 1);
            $rule_terminal = ($deps_str =~ s/^:(?!=)//) ? 1 : 0;   # `target:: prereqs` (double-colon rule): not a prerequisite ':'
            # `target: prereqs ; recipe` - text after an unquoted ';' is the
            # first recipe line (not for target-specific variable assignments).
            my $inline_recipe;
            ($deps_str, $inline_recipe) = split_inline_recipe($deps_str);

            $targets_str =~ s/^\s+|\s+$//g;
            $deps_str =~ s/^\s+|\s+$//g;

            # Transform $(VAR) and $X to $MV{VAR} and $MV{X} in both targets and dependencies
            $targets_str = transform_make_vars($targets_str);
            $deps_str = transform_make_vars($deps_str);

            # Expand variables in target names immediately so rules are stored under expanded names
            # Check cmd_vars first (command-line overrides from recursive make) then MV
            while ($targets_str =~ /\$MV\{([^}]+)\}/) {
                my $var = $1;
                my $val = mv_ref_value($var, 1);
                $targets_str =~ s/\$MV\{\Q$var\E\}/$val/;
            }
            # Fully expand any remaining function calls like $(shell ...)
            # This is needed for targets like $(copts_conf) which depend on $(shell ...)
            if ($targets_str =~ /\$\(/) {
                $targets_str = expand_vars($targets_str);
            }

            # Check for target-specific variable assignment
            # Syntax: target: VAR op value (where op is =, :=, +=, ?=)
            if (my $tsv = parse_target_var($deps_str)) {
                my ($tsv_var, $tsv_op, $tsv_value) = @{$tsv}{qw(var op value)};
                my @targets = split /\s+/, $targets_str;
                for my $target (grep { $_ ne '' } @targets) {
                    my $tsv_key = "$key_makefile\t$target";
                    push @{$target_specific_vars{$tsv_key}}, { %$tsv, seq => ++$pattern_seq };
                    warn "DEBUG: Target-specific variable (include): $target: $tsv_var $tsv_op $tsv_value\n" if $ENV{SMAK_DEBUG};
                }
                next;
            }

            # Handle order-only prerequisites (after |)
            my @deps;
            my @order_only_deps;
            # GNU make expands prerequisite lists when it reads the rule, with
            # the global values (not target-specific ones, and later
            # assignments don't count): lz4 names object directories by
            # $(shell ... $(CPPFLAGS) | md5sum) in a prerequisite.
            if ($deps_str =~ /\$/) {
                while ($deps_str =~ /\$MV\{([^}]+)\}/) {
                    my $var = $1;
                    my $val = mv_ref_value($var, 1);
                    $deps_str =~ s/\$MV\{\Q$var\E\}/$val/;
                }
                $deps_str = expand_vars($deps_str) if $deps_str =~ /\$[({]/;
            }
            if ($targets_str !~ /\S/) {
                # `$(EMPTY): ...` (git: $(UNIT_TEST_PROGS) with no unit tests):
                # make ignores the rule and its recipe; running the recipe's
                # $(call mkdir_p_parent_template) as makefile text printed
                # "mkdir: missing operand"
                $save_current_rule->();
                @current_targets = ();
                @current_suffix_targets = ();
                $current_rule = '';
                @current_rule_locs = ();
                $skip_recipe_lines = 1;
                next;
            }
            if (my @static = static_pattern_lines($targets_str, $deps_str, $inline_recipe, $key_makefile)) {
                push @eval_lines, @static;
                next;
            }
            my $bar_pos = toplevel_index($deps_str, '|');   # order-only | outside $(...)
            if (defined $bar_pos && $deps_str =~ /^(.{$bar_pos})\|\s*(.*)$/s) {
                # Has order-only prerequisites
                my $normal_deps_str = $1;
                my $order_only_str = $2;
                @deps = split_make_words($normal_deps_str);
                @order_only_deps = split_make_words($order_only_str);
                print STDERR "DEBUG parse(include): Found order-only deps for '$targets_str': " . join(", ", @order_only_deps) . "\n" if $ENV{SMAK_DEBUG};
            } else {
                # No order-only prerequisites
                @deps = split_make_words($deps_str);
            }
            @deps = glob_prereqs(grep { $_ ne '' } @deps);
            @order_only_deps = glob_prereqs(grep { $_ ne '' } @order_only_deps);
            # $$ is a literal $ in names; after .SECONDEXPANSION: the
            # prerequisites of an explicit rule are expanded again later
            # (apply_second_expansion), so keep their text
            $second_expansion = 1 if $targets_str =~ /(?:^|\s)\.SECONDEXPANSION(?:\s|$)/;
            my $se_text;
            if ($second_expansion && $deps_str =~ /\x00DOLLAR\x00/) {
                $parse_side_effects = 1;   # not cached
                if ($targets_str =~ /%/) {
                    # a pattern rule's: expanded when the rule is tried
                    @deps = ("\x01SE\x01$deps_str"); @order_only_deps = ();
                } else {
                    $se_text = $deps_str;
                    @deps = (); @order_only_deps = ();
                }
            }
            s/\x00DOLLAR\x00/\$/g for grep { !/^\x01SE\x01/ } @deps, @order_only_deps;

            # Handle multiple targets
            my @targets = split /\s+/, $targets_str;
            @targets = grep { $_ ne '' } @targets;
            s/\x00DOLLAR\x00/\$/g for @targets;

            # Handle .SUFFIXES: directive in included files
            if ($targets_str eq '.SUFFIXES') {
                @suffixes = @deps;
                # Remove $MV{} wrappers from suffixes since they're literal strings
                @suffixes = map {
                    my $s = $_;
                    $s =~ s/\$MV\{([^}]+)\}/$1/g;
                    $s;
                } @suffixes;
                warn "DEBUG: .SUFFIXES set to (in include): " . join(' ', @suffixes) . "\n" if $ENV{SMAK_DEBUG};
            }

            # Check for suffix rules in included files
            my @suffix_targets = ();
            my @non_suffix_targets = ();
            for my $target (@targets) {
                if ($target =~ /^(\.[^.]+)(\.[^.]+)$/) {
                    my ($source_suffix, $target_suffix) = ($1, $2);
                    my $has_source = grep { $_ eq $source_suffix } @suffixes;
                    my $has_target = grep { $_ eq $target_suffix } @suffixes;
                    if (@suffixes && $has_source && $has_target) {
                        push @suffix_targets, $target;
                        my $suffix_key = "$key_makefile\t$source_suffix\t$target_suffix";
                        $suffix_deps{$suffix_key} = [@deps];
                        warn "DEBUG: Found suffix rule $target (in include) ($source_suffix -> $target_suffix)\n" if $ENV{SMAK_DEBUG};
                    } else {
                        push @non_suffix_targets, $target;
                    }
                } else {
                    push @non_suffix_targets, $target;
                }
            }

            @current_targets = @non_suffix_targets;
            @current_suffix_targets = @suffix_targets;
            @current_deps = @deps;  # Store dependencies for multi-output detection
            $current_type = classify_target($current_targets[0]) if @current_targets;
            $current_rule = defined $inline_recipe ? transform_make_vars($inline_recipe) . "\n" : '';
            @current_rule_locs = defined $inline_recipe ? ("$parse_file:$parse_line") : ();

            # Store dependencies for all non-suffix targets
            for my $target (@non_suffix_targets) {
                my $key = "$key_makefile\t$target";
                my $type = classify_target($target);

                if ($type eq 'fixed') {
                    if (exists $fixed_deps{$key}) {
                        push @{$fixed_deps{$key}}, @deps;
                    } else {
                        $fixed_deps{$key} = [@deps];   # a copy: targets of one rule line must not share it
                    }
                    $grouped_siblings{$key} = [@targets] if $grouped && @targets > 1;
                    if (defined $se_text) {
                        push @se_key_order, $key unless grep { /^\x01SE\x01/ } @{$fixed_deps{$key}};
                        push @{$fixed_deps{$key}}, "\x01SE\x01$se_text";
                    }
                    # Store order-only prerequisites
                    if (@order_only_deps) {
                        if (exists $fixed_order_only{$key}) {
                            push @{$fixed_order_only{$key}}, @order_only_deps;
                        } else {
                            $fixed_order_only{$key} = [@order_only_deps];
                        }
                    }
                } elsif ($type eq 'pattern') {
                    # Pattern rules can have multiple variants with different dependencies
                    # Store each variant's dependencies as a separate arrayref
                    # Initialize arrays if this is the first pattern rule for this target
                    $pattern_deps{$key} = [] unless exists $pattern_deps{$key};
                    $pattern_order_only{$key} = [] unless exists $pattern_order_only{$key};
                    # Append this variant's dependencies
                    push @{$pattern_deps{$key}}, [@deps];
                    push @{$pattern_order_only{$key}}, [@order_only_deps];
                    push @{$pattern_meta{$key}}, (++$pattern_seq) . " $rule_terminal";
                    warn "DEBUG: Added pattern deps variant for $key in included file (now have " . scalar(@{$pattern_deps{$key}}) . " variants)\n" if $ENV{SMAK_DEBUG};
                } elsif ($type eq 'pseudo') {
                    if (exists $pseudo_deps{$key}) {
                        push @{$pseudo_deps{$key}}, @deps;
                    } else {
                        $pseudo_deps{$key} = [@deps];
                    }
                    # Store order-only prerequisites
                    if (@order_only_deps) {
                        if (exists $pseudo_order_only{$key}) {
                            push @{$pseudo_order_only{$key}}, @order_only_deps;
                        } else {
                            $pseudo_order_only{$key} = [@order_only_deps];
                        }
                    }
                }

                # The default goal is the first target of the first rule
                # make reads, in an included makefile too (TightVNC's
                # cfb16/Makefile includes the file with `all:` and then
                # adds rules of its own)
                $default_target = $target
                    if !defined $default_target && $type eq 'fixed' && $target !~ /\$/;
            }

            next;
            }  # end if ($colon_pos > 0)
        }

        # Rule command
        if ($line =~ /^\t(.*)$/ && (@current_targets || @current_suffix_targets)) {
            my $cmd = $1;

            # Handle line continuations for command lines
            while ($cmd =~ /\\$/) {
                $cmd =~ s/\\$/ /;  # Replace backslash with space
                my $next = $read_line->();
                last unless defined $next;
                chomp $next;
                $next =~ s/^\s+//;  # Remove leading whitespace from continuation line
                $cmd .= $next;
            }

            $cmd = transform_make_vars($cmd);
            $current_rule .= "$cmd\n";
            push @current_rule_locs, "$parse_file:$parse_line";
            next;
        }

        # A line that is no rule, assignment or directive: make stops with
        # "missing separator" unless it expands to nothing
        check_missing_separator($line, scalar(@current_targets), $raw_line);

        # If we get here with a current target, save it
        $save_current_rule->() if @current_targets;
    }

    # Save the last rule if any
    $save_current_rule->();

    close($fh);
    $makefile = $saved_makefile;

    # Always do this
    init_ignore_dirs();

    # Initialize optimizations once (first time any makefile is parsed)
    warn "DEBUG: Checking if init needed - inactive_patterns has " . scalar(keys %inactive_patterns) . " entries\n" if $ENV{SMAK_DEBUG};
    if (!%inactive_patterns) {
        warn "DEBUG: Initializing ignore dirs and inactive patterns\n" if $ENV{SMAK_DEBUG};
        detect_inactive_patterns();
    } else {
        warn "DEBUG: Skipping pattern detection - inactive_patterns already populated\n" if $ENV{SMAK_DEBUG};
    }

    # Don't save state here - let the main parse_makefile save it after everything is parsed
    # Saving here causes incomplete cache if recursive make runs before main Makefile finishes
}

sub get_default_target {
    # .DEFAULT_GOAL set by the makefile wins over its first target
    my $dg = $cmd_vars{'.DEFAULT_GOAL'} // $MV{'.DEFAULT_GOAL'};
    if (defined $dg) {
        $dg = expand_vars(format_output($dg));
        $dg =~ s/^\s+|\s+$//g;
        return $dg if $dg ne '';
    }
    return $default_target;
}

# Initialize ignored directories from SMAK_IGNORE_DIRS environment variable
# Format: colon-separated list like "/usr/include:/usr/local/include"
sub init_ignore_dirs {
    warn "DEBUG: init_ignore_dirs() called, \@ignore_dirs has " . scalar(@ignore_dirs) . " entries\n" if $ENV{SMAK_DEBUG};
    warn "DEBUG: SMAK_IGNORE_DIRS = '" . ($ENV{SMAK_IGNORE_DIRS} || "(not set)") . "'\n" if $ENV{SMAK_DEBUG};

    return if @ignore_dirs;  # Already initialized

    if ($ENV{SMAK_IGNORE_DIRS}) {
        @ignore_dirs = split(':', $ENV{SMAK_IGNORE_DIRS});
        warn "DEBUG: Split into " . scalar(@ignore_dirs) . " directories\n" if $ENV{SMAK_DEBUG};

        # Cache directory mtimes for efficient checking
        for my $dir (@ignore_dirs) {
            if (-d $dir) {
                $ignore_dir_mtimes{$dir} = (stat($dir))[9];
                warn "DEBUG: Ignoring directory '$dir' (mtime=" . $ignore_dir_mtimes{$dir} . ")\n" if $ENV{SMAK_DEBUG};
            } else {
                warn "WARNING: SMAK_IGNORE_DIRS contains non-existent directory: $dir\n";
            }
        }
    }
}

# Check if a file is under an ignored directory
# Returns the ignored directory path if found, undef otherwise
sub is_ignored_dir {
    my ($file) = @_;

    for my $dir (@ignore_dirs) {
        # Check if file is under this directory
        if ($file =~ m{^\Q$dir\E(/|$)}) {
            return $dir;
        }
    }

    return undef;
}

# Detect which implicit rule patterns are inactive (don't exist in the project)
# This is called once at startup to optimize away unnecessary pattern checks
sub detect_inactive_patterns {
    warn "DEBUG: detect_inactive_patterns() called\n" if $ENV{SMAK_DEBUG};

    # Check for RCS version control files
    # Quick heuristic: if no RCS directory exists in common locations, mark as inactive
    my $has_rcs = 0;
    if (-d "RCS" || -d "src/RCS" || -d "../RCS") {
        $has_rcs = 1;
    } else {
        # Also check if any ,v files exist in current directory
        my @rcs_files = glob("*,v");  # Note: comma before v, not dot
        $has_rcs = 1 if @rcs_files;
    }

    if (!$has_rcs) {
        $inactive_patterns{'RCS'} = 1;
        warn "DEBUG: RCS patterns marked inactive (no RCS files detected)\n" if $ENV{SMAK_DEBUG};
    } else {
        warn "DEBUG: RCS files detected in project, keeping RCS patterns active\n" if $ENV{SMAK_DEBUG};
    }

    # Check for SCCS version control files
    my $has_sccs = 0;
    if (-d "SCCS" || -d "src/SCCS" || -d "../SCCS") {
        $has_sccs = 1;
    } else {
        # Also check if any s.* files exist in current directory
        my @sccs_files = glob("s.*");
        $has_sccs = 1 if @sccs_files;
    }

    if (!$has_sccs) {
        $inactive_patterns{'SCCS'} = 1;
        warn "DEBUG: SCCS patterns marked inactive (no SCCS files detected)\n" if $ENV{SMAK_DEBUG};
    } else {
        warn "DEBUG: SCCS files detected in project, keeping SCCS patterns active\n" if $ENV{SMAK_DEBUG};
    }

    # Debug: show final state
    if ($ENV{SMAK_DEBUG}) {
        warn "DEBUG: Inactive patterns after detection: " . join(", ", map { "$_=$inactive_patterns{$_}" } keys %inactive_patterns) . "\n";
    }
}

# Check if a file matches inactive implicit rule patterns
# Returns 1 if the file should be skipped (inactive pattern), 0 otherwise
sub is_inactive_pattern {
    my ($file) = @_;

    # Debug: show what we're checking and what patterns are inactive (level 2+)
    if (($ENV{SMAK_DEBUG} || 0) >= 2 && ($file =~ /RCS/ || $file =~ /SCCS/ || $file =~ /,v/ || $file =~ /^s\./)) {
        my $rcs_inactive = $inactive_patterns{'RCS'} || 0;
        my $sccs_inactive = $inactive_patterns{'SCCS'} || 0;
        warn "DEBUG is_inactive_pattern: checking '$file' (RCS=$rcs_inactive, SCCS=$sccs_inactive)\n";
    }

    # Check RCS patterns if inactive
    if ($inactive_patterns{'RCS'}) {
        return 1 if $file =~ m{(?:^|/)RCS/};  # RCS/ directory anywhere in path
        return 1 if $file =~ /,v+$/;           # ,v suffix (possibly repeated)
        return 1 if $file =~ /,v,/;            # Multiple ,v suffixes (recursive pattern)
    }

    # Check SCCS patterns if inactive
    if ($inactive_patterns{'SCCS'}) {
        return 1 if $file =~ m{(?:^|/)SCCS/};  # SCCS/ directory anywhere in path
        return 1 if $file =~ m{(?:^|/)s\.};    # s.* prefix (anywhere after /)
    }

    return 0;
}

# Get cache directory for current project
# Returns undef if caching is disabled
sub get_cache_dir {
    use Cwd 'abs_path';
    use File::Basename;

    # Determine cache directory
    # Caching is always enabled by default (rules don't change unless makefiles change)
    my $cdir = $ENV{SMAK_CACHE_DIR};
    if (defined $cdir) {
        # Disable caching for "off" or "0"
        return undef if ($cdir eq "off" || $cdir eq "0");
        # Use default location for "default" or "1"
        # (fall through to default calculation below)
        unless ($cdir eq "default" || $cdir eq "1") {
            # Use specified path
            return $cdir;
        }
    }

    # Default: /tmp/<user>/smak/<project>/
    my $user = $ENV{USER} || $ENV{USERNAME} || 'unknown';
    my $cwd = Cwd::getcwd();
    my $proj_name = basename($cwd);

    return "/tmp/$user/smak/$proj_name";
}

# Get directory for job-server port files
# Always returns a directory (used for all port files, not just when caching)
sub get_port_file_dir {
    my $user = $ENV{USER} || $ENV{USERNAME} || 'unknown';
    my $dir = "/tmp/$user/smak";

    # Create directory if it doesn't exist
    unless (-d $dir) {
        use File::Path qw(make_path);
        make_path($dir) or warn "WARNING: Cannot create port file directory '$dir': $!\n";
    }

    return $dir;
}

# Get path to cache file for given makefile
sub get_cache_file {
    my ($makefile_path) = @_;

    my $dir = get_cache_dir();
    return undef unless $dir;

    # Create cache directory if it doesn't exist
    unless (-d $dir) {
        use File::Path qw(make_path);
        make_path($dir) or do {
            warn "WARNING: Cannot create cache directory '$dir': $!\n";
            return undef;
        };
    }

    # Use makefile path as cache key (encode slashes to allow per-makefile caches)
    use Cwd 'abs_path';
    my $abs = abs_path($makefile_path) || $makefile_path;
    (my $key = $abs) =~ s/[\/]/_/g;
    my $cache_file = "$dir/$key.cache";
    return $cache_file;
}

# Save learned dependency orderings to cache dir
sub save_learned_orderings {
    my $dir = get_cache_dir();
    return unless $dir && -d $dir;
    my $file = "$dir/dep_orderings.pl";

    # Nothing to save
    return unless %learned_dep_orderings;

    open(my $fh, '>', $file) or do {
        warn "WARNING: Cannot write learned orderings '$file': $!\n";
        return;
    };
    print $fh "# Smak learned dependency orderings - " . localtime() . "\n";
    print $fh "# Auto-generated: discovered cross-job dependencies\n";
    print $fh "%Smak::learned_dep_orderings = (\n";
    for my $dep (sort keys %learned_dep_orderings) {
        my $producer = $learned_dep_orderings{$dep};
        print $fh "    " . _quote_string($dep) . " => " . _quote_string($producer) . ",\n";
    }
    print $fh ");\n1;\n";
    close($fh);
    print STDERR "Saved " . scalar(keys %learned_dep_orderings) . " learned orderings to $file\n" if $ENV{SMAK_DEBUG};
}

# Load learned dependency orderings from cache dir
sub load_learned_orderings {
    my $dir = get_cache_dir();
    return unless $dir;
    my $file = "$dir/dep_orderings.pl";
    return unless -f $file;

    # Expire if older than 7 days
    my $age = time() - (stat($file))[9];
    if ($age > 7 * 86400) {
        unlink $file;
        return;
    }

    do $file;
    if ($@) {
        warn "WARNING: Error loading learned orderings '$file': $@\n";
        %learned_dep_orderings = ();
    } else {
        print STDERR "Loaded " . scalar(keys %learned_dep_orderings) . " learned orderings from $file\n" if $ENV{SMAK_DEBUG};
    }
}

# Save current state to cache file
# Cache validity also depends on the smak code that produced it: a parser
# change must not reuse rules parsed by an older smak.  CACHE_VERSION is kept
# for deliberate format bumps; the module mtimes/sizes catch everything else.
sub cache_signature {
    my @sig = ($CACHE_VERSION, $switch{r} ? 'r' : '');   # -r: no built-in rules
    my $dir = dirname(__FILE__);
    for my $m (qw(Smak.pm SmakCMake.pm SmakCMakeInterp.pm)) {
        my @st = stat("$dir/$m");
        push @sig, @st ? "$st[9].$st[7]" : '-';
    }
    return join(':', @sig);
}

sub save_state_cache {
    my ($makefile_path) = @_;

    my $cache_file = get_cache_file($makefile_path);
    return unless $cache_file;
    if ($parse_side_effects) {
        warn "DEBUG: Not caching '$makefile_path' (parse printed output)\n" if $ENV{SMAK_DEBUG};
        unlink $cache_file;
        return;
    }

    warn "DEBUG: Saving state to '$cache_file'\n" if $ENV{SMAK_DEBUG};

    # Written to a private file and renamed into place: smak processes
    # sharing the cache dir (parallel test runs) must never load a
    # half-written cache.
    my $tmp_cache = "$cache_file.$$.tmp";
    open(my $fh, '>', $tmp_cache) or do {
        warn "WARNING: Cannot write cache file '$cache_file': $!\n";
        return;
    };

    # Write Perl code to restore state
    print $fh "# Smak state cache generated " . localtime() . "\n";
    print $fh "# DO NOT EDIT - automatically generated\n\n";

    # Save cache version for invalidation
    print $fh "# Cache version\n";
    print $fh "\$Smak::_cache_version = " . _quote_string(cache_signature()) . ";\n\n";

    # Save cmd_vars fingerprint for recursive make cache validation
    # When a sub-makefile is parsed with command-line variable overrides,
    # the cache is only valid if the same overrides are present
    print $fh "# Command-line variable overrides at parse time\n";
    print $fh "\@Smak::remake_includes = (\n";
    print $fh "    [" . _quote_string($_->[0]) . ", $_->[1], " . _quote_string($_->[2]) . "],\n" for @remake_includes;
    print $fh ");\n\n";
    print $fh "\@Smak::_cached_shell_log = (\n";
    print $fh "    [" . _quote_string($_->[0]) . ", " . _quote_string($_->[1]) . "],\n" for @parse_shell_log;
    print $fh ");\n\n";
    print $fh "\%Smak::_cached_cmd_vars = (\n";
    for my $var (sort keys %cmd_vars) {
        print $fh "    " . _quote_string($var) . " => " . _quote_string($cmd_vars{$var}) . ",\n";
    }
    print $fh ");\n\n";

    # The parse holds for the environment it was made in, and for the same
    # goals if the makefile looks at them
    print $fh "\$Smak::_cached_env = " . _quote_string(env_signature(\%env_vars)) . ";\n";
    print $fh "\$Smak::_cached_goals = " . _quote_string($goals_mentioned ? "@cmd_goals" : undef) . ";\n\n";

    # Save file mtimes and sizes for validation
    print $fh "# File mtimes and sizes for cache validation\n";
    print $fh "\%Smak::parsed_file_mtimes = (\n";
    for my $file (sort keys %parsed_file_mtimes) {
        my $info = $parsed_file_mtimes{$file};
        my ($mtime, $size) = ref($info) eq 'ARRAY' ? @$info : ($info, 0);
        print $fh "    " . _quote_string($file) . " => [" . _quote_string($mtime) . ", $size],\n";
    }
    print $fh ");\n\n";

    # Save default target
    if (defined $default_target) {
        print $fh "\$Smak::default_target = " . _quote_string($default_target) . ";\n\n";
    }

    # Save MV hash
    print $fh "# Makefile variables\n";
    print $fh "\%Smak::MV = (\n";
    for my $var (sort keys %MV) {
        # The environment's own values are not written to the file (it may
        # hold secrets); load_state_cache takes them from the environment.
        next if is_env_value($var);
        next if $var eq 'MAKECMDGOALS' && !$goals_mentioned;
        print $fh "    " . _quote_string($var) . " => " . _quote_string($MV{$var}) . ",\n";
    }
    print $fh ");\n\n";
    _save_hash($fh, "exported_vars", \%exported_vars);

    # Save rules and dependencies
    _save_hash($fh, "fixed_rule", \%fixed_rule);
    _save_hash($fh, "rule_locs", \%rule_locs);
    _save_hash($fh, "recipe_locs_by_text", \%recipe_locs_by_text);
    _save_hash($fh, "fixed_deps", \%fixed_deps);
    _save_hash($fh, "fixed_order_only", \%fixed_order_only);
    _save_hash($fh, "pattern_rule", \%pattern_rule);
    _save_hash($fh, "pattern_deps", \%pattern_deps);
    _save_hash($fh, "pattern_order_only", \%pattern_order_only);
    _save_hash($fh, "pattern_meta", \%pattern_meta);
    _save_hash($fh, "grouped_siblings", \%grouped_siblings);
    _save_hash($fh, "pattern_cancelled", \%pattern_cancelled);
    _save_hash($fh, "static_stem", \%static_stem);
    _save_hash($fh, "pseudo_rule", \%pseudo_rule);
    _save_hash($fh, "pseudo_deps", \%pseudo_deps);
    _save_hash($fh, "pseudo_order_only", \%pseudo_order_only);
    _save_hash($fh, "suffix_rule", \%suffix_rule);
    _save_hash($fh, "suffix_deps", \%suffix_deps);
    _save_hash($fh, "multi_output_siblings", \%multi_output_siblings);

    # Save suffixes list
    print $fh "# Suffixes\n";
    print $fh "\@Smak::suffixes = (" . join(", ", map { _quote_string($_) } @suffixes) . ");\n\n";

    # Save vpath
    print $fh "# VPATH directories\n";
    print $fh "\%Smak::vpath = (\n";
    for my $pattern (sort keys %vpath) {
        my @dirs = @{$vpath{$pattern}};
        print $fh "    " . _quote_string($pattern) . " => [" . join(", ", map { _quote_string($_) } @dirs) . "],\n";
    }
    print $fh ");\n\n";

    # Save inactive patterns
    print $fh "# Inactive patterns\n";
    print $fh "\%Smak::inactive_patterns = (\n";
    for my $pattern (sort keys %inactive_patterns) {
        print $fh "    " . _quote_string($pattern) . " => " . $inactive_patterns{$pattern} . ",\n";
    }
    print $fh ");\n\n";

    # Save target-specific variables
    print $fh "# Target-specific variables\n";
    print $fh "\%Smak::target_specific_vars = (\n";
    for my $key (sort keys %target_specific_vars) {
        my $mods = $target_specific_vars{$key};
        print $fh "    " . _quote_string($key) . " => [\n";
        for my $mod (@$mods) {
            print $fh "        { var => " . _quote_string($mod->{var})
                     . ", op => " . _quote_string($mod->{op})
                     . ", value => " . _quote_string($mod->{value})
                     . join('', map { $mod->{$_} ? ", $_ => 1" : '' } qw(export unexport override private))
                     . ($mod->{seq} ? ", seq => " . ($mod->{seq} + 0) : '') . " },\n";
        }
        print $fh "    ],\n";
    }
    print $fh ");\n\n";

    # Ensure do() returns a true value
    print $fh "1;\n";

    if (close($fh)) {
        rename($tmp_cache, $cache_file) or unlink($tmp_cache);
    } else {
        unlink($tmp_cache);
    }
    warn "DEBUG: State saved successfully\n" if $ENV{SMAK_DEBUG};
}

# Load state from cache file if valid
# Returns 1 if loaded successfully, 0 otherwise
sub load_state_cache {
    my ($makefile_path) = @_;

    my $cache_file = get_cache_file($makefile_path);
    return 0 unless $cache_file;
    return 0 unless -f $cache_file;

    warn "DEBUG: Checking cache file '$cache_file'\n" if $ENV{SMAK_DEBUG};

    # Load the cache file
    our ($_cached_env, $_cached_goals);
    undef $_cached_env;
    undef $_cached_goals;
    my $result = do $cache_file;
    unless (defined $result) {
        if ($@) {
            warn "WARNING: Error loading cache: $@\n" if $ENV{SMAK_DEBUG};
        } elsif ($!) {
            warn "WARNING: Cannot read cache file: $!\n" if $ENV{SMAK_DEBUG};
        }
        return 0;
    }

    # Check cache version
    our $_cache_version;
    if (!defined $_cache_version || $_cache_version ne cache_signature()) {
        warn "DEBUG: Cache invalid - version mismatch (cache=" . ($_cache_version // "none") . ", current=" . cache_signature() . ")\n" if $ENV{SMAK_DEBUG};
        return 0;
    }

    # Check that cmd_vars match (for recursive make sub-makefiles)
    our %_cached_cmd_vars;
    my $cmd_vars_match = 1;
    if (keys %cmd_vars != keys %_cached_cmd_vars) {
        $cmd_vars_match = 0;
    } else {
        for my $var (keys %cmd_vars) {
            if (!exists $_cached_cmd_vars{$var} || $cmd_vars{$var} ne $_cached_cmd_vars{$var}) {
                $cmd_vars_match = 0;
                last;
            }
        }
    }
    unless ($cmd_vars_match) {
        warn "DEBUG: Cache invalid - cmd_vars mismatch\n" if $ENV{SMAK_DEBUG};
        %_cached_cmd_vars = ();
        return 0;
    }
    %_cached_cmd_vars = ();

    if (($_cached_env // '') ne env_signature(importable_env())) {
        warn "DEBUG: Cache invalid - environment changed\n" if $ENV{SMAK_DEBUG};
        return 0;
    }
    if (defined $_cached_goals && $_cached_goals ne "@cmd_goals") {
        warn "DEBUG: Cache invalid - goals changed\n" if $ENV{SMAK_DEBUG};
        return 0;
    }

    # Check that the current Makefile is the one this cache was made for
    use Cwd 'abs_path';
    my $abs_makefile = abs_path($makefile_path) || $makefile_path;
    unless (exists $parsed_file_mtimes{$abs_makefile}) {
        warn "DEBUG: Cache invalid - current Makefile '$abs_makefile' not in cached files\n" if $ENV{SMAK_DEBUG};
        return 0;
    }

    # Validate cache - check if any makefile has changed (mtime or size)
    my $cache_mtime = (Time::HiRes::stat($cache_file))[9];
    for my $file (keys %parsed_file_mtimes) {
        if (-e $file) {
            my @st = Time::HiRes::stat($file);
            my ($file_mtime, $file_size) = (sprintf('%.6f', $st[9]), $st[7]);
            my $cached = $parsed_file_mtimes{$file};
            my ($cached_mtime, $cached_size) = ref($cached) eq 'ARRAY' ? @$cached : ($cached, 0);
            if ($cached_mtime == -1 || $file_mtime ne $cached_mtime || $file_size != $cached_size || $file_mtime > $cache_mtime) {
                warn "DEBUG: Cache invalid - '$file' has changed\n" if $ENV{SMAK_DEBUG};
                return 0;
            }
        } else {
            my $cached = $parsed_file_mtimes{$file};
            next if ref($cached) eq 'ARRAY' && $cached->[0] == -1;  # still missing
            warn "DEBUG: Cache invalid - '$file' no longer exists\n" if $ENV{SMAK_DEBUG};
            return 0;
        }
    }

    # Re-run the parse's $(shell) commands: make runs them on every read,
    # for their side effects too; different output means a stale parse.
    our @_cached_shell_log;
    for my $entry (@_cached_shell_log) {
        my ($cmd, $out) = @$entry;
        if (run_make_shell($cmd) ne $out) {
            warn "DEBUG: Cache invalid - \$(shell $cmd) output changed\n" if $ENV{SMAK_DEBUG};
            @_cached_shell_log = ();
            return 0;
        }
    }
    @parse_shell_log = @_cached_shell_log;
    @_cached_shell_log = ();

    # What save_state_cache left out of %MV
    import_environment(1);
    $goals_mentioned = defined $_cached_goals;
    unless ($goals_mentioned) {
        delete $MV{MAKECMDGOALS};
        $MV{MAKECMDGOALS} = "@cmd_goals" if @cmd_goals;
    }

    warn "DEBUG: Cache loaded successfully\n" if $ENV{SMAK_DEBUG};
    return 1;
}

# Helper: save a hash to cache file
sub _save_hash {
    my ($fh, $name, $hashref) = @_;

    print $fh "# $name\n";
    print $fh "\%Smak::$name = (\n";
    for my $key (sort keys %$hashref) {
        my $val = $hashref->{$key};
        if (ref($val) eq 'ARRAY') {
            print $fh "    " . _quote_string($key) . " => [" . join(", ", map { _serialize_value($_) } @$val) . "],\n";
        } else {
            print $fh "    " . _quote_string($key) . " => " . _quote_string($val) . ",\n";
        }
    }
    print $fh ");\n\n";
}

# Helper: serialize a value (handles nested arrays)
sub _serialize_value {
    my ($val) = @_;
    if (ref($val) eq 'ARRAY') {
        return "[" . join(", ", map { _serialize_value($_) } @$val) . "]";
    } else {
        return _quote_string($val);
    }
}

# Helper: quote a string for Perl code
sub _quote_string {
    my ($str) = @_;
    return 'undef' unless defined $str;
    $str =~ s/\\/\\\\/g;  # Escape backslashes
    $str =~ s/'/\\'/g;    # Escape single quotes
    return "'$str'";
}

# Cache for vpath resolutions to avoid repeated lookups
our %vpath_cache;
# Names that are vpath search results: they keep their spelling (a leading
# ./ included), unlike prerequisite names written in the makefile
our %vpath_found;

# Resolve a file through vpath directories
sub resolve_vpath {
    my ($file, $dir) = @_;

    # Check cache first - key includes both file and dir for correctness
    my $cache_key = "$dir\t$file";
    if (exists $vpath_cache{$cache_key}) {
        return $vpath_cache{$cache_key};
    }

    # Skip inactive implicit rule patterns (e.g., RCS/SCCS if not present in project)
    # This avoids unnecessary vpath resolution and debug spam for patterns that don't exist
    if (is_inactive_pattern($file)) {
        warn "DEBUG vpath: Skipping inactive pattern file '$file'\n" if ($ENV{SMAK_DEBUG} || 0) >= 2;
        $vpath_cache{$cache_key} = $file;
        return $file;  # Return as-is without vpath resolution
    }

    # Skip files in ignored directories (e.g., /usr/include, /usr/local/include)
    # These are system directories that won't change, so no need for vpath resolution
    if (is_ignored_dir($file)) {
        $vpath_cache{$cache_key} = $file;
        return $file;  # Return as-is, system files don't need vpath resolution
    }

    # Early exit if no vpath patterns are defined - no point in checking
    unless (keys %vpath) {
        $vpath_cache{$cache_key} = $file;
        return $file;  # No vpath to search, return original
    }

    # Check if file exists in current directory first
    my $file_path = $file =~ m{^/} ? $file : "$dir/$file";
    if (-e $file_path) {
        # File found in current directory (common case, no debug needed)
        $vpath_cache{$cache_key} = $file;
        return $file;
    }

    print STDERR "DEBUG vpath: '$file' not in current dir, checking vpath patterns\n" if $ENV{SMAK_DEBUG};

    # Debug: show available vpath patterns
    if ($ENV{SMAK_DEBUG} && keys %vpath) {
        print STDERR "DEBUG vpath: Available patterns:\n";
        for my $p (keys %vpath) {
            print STDERR "DEBUG vpath:   '$p' => [" . join(", ", @{$vpath{$p}}) . "]\n";
        }
    } elsif ($ENV{SMAK_DEBUG}) {
        print STDERR "DEBUG vpath: No vpath patterns defined!\n";
    }

    # Try vpath patterns, then VPATH
    for my $pattern ((sort grep { $_ ne "\tVPATH" } keys %vpath),
                     (exists $vpath{"\tVPATH"} ? "\tVPATH" : ())) {
        # Convert pattern to regex (% matches anything)
        my $pattern_re = quotemeta($pattern);
        $pattern_re =~ s/\\%/.*?/g;

        if ($pattern eq "\tVPATH" || $file =~ /^$pattern_re$/) {
            print STDERR "DEBUG vpath: '$file' matches pattern '$pattern'\n" if $ENV{SMAK_DEBUG};
            # File matches this vpath pattern, search directories
            for my $vpath_dir (@{$vpath{$pattern}}) {
                # make uses the path as the vpath entry spells it (absolute
                # stays absolute: zstd's `$(LIB_SRCDIR)/common` is `.../lib//common`,
                # which stripping "$dir/" turned into /common/x.c)
                my $candidate = "$vpath_dir/$file";
                my $check = $candidate =~ m{^/} ? $candidate : "$dir/$candidate";
                print STDERR "DEBUG vpath:   trying '$check'\n" if $ENV{SMAK_DEBUG};
                if (-e $check) {
                    print STDERR "DEBUG vpath: ✓ resolved '$file' → '$candidate' via vpath\n" if $ENV{SMAK_DEBUG};
                    $vpath_cache{$cache_key} = $candidate;
                    $vpath_found{$candidate} = 1;
                    return $candidate;
                }
            }
        }
    }

    # Not found via vpath, return original (and cache the negative result)
    print STDERR "DEBUG vpath: '$file' not found via vpath, returning as-is\n" if $ENV{SMAK_DEBUG};
    $vpath_cache{$cache_key} = $file;
    return $file;
}

sub get_rules {
    return {
        fixed_rule => \%fixed_rule,
        fixed_deps => \%fixed_deps,
        pattern_rule => \%pattern_rule,
        pattern_deps => \%pattern_deps,
        pseudo_rule => \%pseudo_rule,
        pseudo_deps => \%pseudo_deps,
        variables => \%MV,
    };
}

sub parse_ninja {
    my ($ninja_file) = @_;

    $makefile = $ninja_file;
    undef $default_target;

    # Reset state
    %fixed_rule = ();
    %rule_locs = ();
    %recipe_locs_by_text = ();
    %fixed_deps = ();
    %pattern_rule = ();
    %pattern_deps = ();
    %pseudo_rule = ();
    %pseudo_deps = ();
    %MV = ();
    %phony_targets = ();

    # Ninja-specific: track rules and their properties
    my %ninja_rules;  # rule_name => {command, description, deps, depfile, ...}
    my %ninja_vars;   # global ninja variables

    open(my $fh, '<', $ninja_file) or die "Cannot open $ninja_file: $!";

    my $current_section = '';  # 'rule', 'build', or ''
    my $current_rule_name = '';
    my $current_build_output = '';
    my %current_build_vars;

    while (my $line = <$fh>) {
        chomp $line;

        # Skip comments and empty lines
        next if $line =~ /^\s*#/ || $line =~ /^\s*$/;

        # Global variable assignment
        if ($line =~ /^(\w+)\s*=\s*(.*)$/ && $current_section eq '') {
            my ($var, $value) = ($1, $2);
            $ninja_vars{$var} = $value;
            $MV{$var} = $value;
            next;
        }

        # Rule definition
        if ($line =~ /^rule\s+(\S+)/) {
            $current_section = 'rule';
            $current_rule_name = $1;
            $ninja_rules{$current_rule_name} = {};
            next;
        }

        # Rule properties (indented lines after 'rule')
        if ($current_section eq 'rule' && $line =~ /^\s+(\w+)\s*=\s*(.*)$/) {
            my ($prop, $value) = ($1, $2);
            $ninja_rules{$current_rule_name}{$prop} = $value;
            next;
        }

        # Build statement
        if ($line =~ /^build\s+(.+?)\s*:\s*(\S+)(?:\s+(.*))?$/) {
            # End previous build if any
            if ($current_build_output) {
                _save_ninja_build(\%ninja_rules, $current_build_output, \%current_build_vars);
            }

            $current_section = 'build';
            $current_build_output = $1;
            my $rule_name = $2;
            my $inputs = $3 || '';

            # Parse outputs (can be multiple with |)
            my @outputs = split /\s*\|\s*/, $current_build_output;
            my $output = $outputs[0];  # Use first output as main target

            # Parse inputs (can have implicit deps with |)
            my @input_parts = split /\s*\|\s*/, $inputs;
            my @deps = $input_parts[0] ? (split /\s+/, $input_parts[0]) : ();
            @deps = grep { $_ ne '' } @deps;

            %current_build_vars = (
                rule => $rule_name,
                inputs => \@deps,
                output => $output,
            );
            next;
        }

        # Build variables (indented lines after 'build')
        if ($current_section eq 'build' && $line =~ /^\s+(\w+)\s*=\s*(.*)$/) {
            my ($var, $value) = ($1, $2);
            $current_build_vars{$var} = $value;
            next;
        }

        # Non-indented line ends current section
        if ($line !~ /^\s/ && $current_section ne '') {
            if ($current_section eq 'build' && $current_build_output) {
                _save_ninja_build(\%ninja_rules, $current_build_output, \%current_build_vars);
                $current_build_output = '';
                %current_build_vars = ();
            }
            $current_section = '';
        }
    }

    # Save last build if any
    if ($current_build_output) {
        _save_ninja_build(\%ninja_rules, $current_build_output, \%current_build_vars);
    }

    close($fh);
}

sub _save_ninja_build {
    my ($ninja_rules, $build_output, $build_vars) = @_;

    my $output = $build_vars->{output};
    my $rule_name = $build_vars->{rule};
    my @inputs = @{$build_vars->{inputs} || []};

    return unless $output && $rule_name;

    # Get rule template
    my $rule = $ninja_rules->{$rule_name} || {};
    my $command = $rule->{command} || '';

    # Expand variables in command
    # Replace ninja variables like $in, $out, $ARGS, etc.
    my %var_map = (
        'in' => join(' ', @inputs),
        'out' => $output,
    );

    # Add build-specific variables
    for my $var (keys %$build_vars) {
        next if $var eq 'rule' || $var eq 'inputs' || $var eq 'output';
        $var_map{$var} = $build_vars->{$var};
    }

    # Expand variables in command
    # First pass: expand known variables
    for my $var (keys %var_map) {
        my $value = $var_map{$var};
        $command =~ s/\$$var\b/$value/g;
        $command =~ s/\$\{$var\}/$value/g;
    }

    # Second pass: expand any remaining $VAR to empty string (undefined variables)
    $command =~ s/\$\{?([A-Z_][A-Z0-9_]*)\}?//g;

    # Extract compiler commands and convert to variables
    # This makes it easier to change compilers in the generated Makefile
    if ($command =~ /^\s*(\S*\/)?(\S+?)\s+/) {
        my $compiler_path = $1 || '';
        my $compiler = $2;

        # Detect C++ compilers
        if ($compiler =~ /^(c\+\+|g\+\+|clang\+\+|icpc|CC)$/) {
            # Store the full compiler command if not already set
            unless (exists $MV{CXX} && $MV{CXX} ne '') {
                $MV{CXX} = $compiler_path . $compiler;
            }
            # Replace compiler in command with $(CXX)
            $command =~ s/^\s*\Q$compiler_path$compiler\E/\$MV{CXX}/;
        }
        # Detect C compilers
        elsif ($compiler =~ /^(cc|gcc|clang|icc)$/) {
            # Store the full compiler command if not already set
            unless (exists $MV{CC} && $MV{CC} ne '') {
                $MV{CC} = $compiler_path . $compiler;
            }
            # Replace compiler in command with $(CC)
            $command =~ s/^\s*\Q$compiler_path$compiler\E/\$MV{CC}/;
        }
        # Detect linker/archiver commands
        elsif ($compiler =~ /^(ar|ld|ranlib)$/) {
            my $var = uc($compiler);
            unless (exists $MV{$var} && $MV{$var} ne '') {
                $MV{$var} = $compiler_path . $compiler;
            }
            $command =~ s/^\s*\Q$compiler_path$compiler\E/\$MV{$var}/;
        }
    }

    # Handle DEPFILE tracking
    my $depfile = $build_vars->{DEPFILE} || $build_vars->{depfile};
    if ($depfile) {
        # Expand depfile path
        for my $var (keys %var_map) {
            my $value = $var_map{$var};
            $depfile =~ s/\$$var\b/$value/g;
            $depfile =~ s/\$\{$var\}/$value/g;
        }

        # If depfile exists, parse it for additional dependencies
        if (-f $depfile) {
            my @dep_deps = _parse_depfile($depfile);
            push @inputs, @dep_deps;
        }
    }

    # Check if this is a phony target
    if ($rule_name =~ /^phony$/i) {
        $phony_targets{$output} = 1;
    }

    # Store in smak format
    my $key = "$makefile\t$output";
    $fixed_deps{$key} = \@inputs;
    $fixed_rule{$key} = $command;

    # Set default target (skip targets with variables or special targets)
    if (!defined $default_target) {
        # Skip targets with unexpanded variables
        if ($output =~ /\$/) {
            warn "DEBUG: add_rule skipping target with variable: '$output'\n" if $ENV{SMAK_DEBUG};
        }
        # Skip special targets (but NOT .PHONY targets - those are valid defaults)
        elsif ($output =~ /^\./) {
            warn "DEBUG: add_rule skipping special target: '$output'\n" if $ENV{SMAK_DEBUG};
        }
        else {
            $default_target = $output;
            warn "DEBUG: add_rule setting default target to: '$output'\n" if $ENV{SMAK_DEBUG};
        }
    }
}

sub _parse_depfile {
    my ($depfile) = @_;

    open(my $fh, '<', $depfile) or return ();

    my @deps;
    my $content = do { local $/; <$fh> };
    close($fh);

    # Dependency files are in Makefile format: target: dep1 dep2 dep3
    # Can span multiple lines with backslash continuation
    $content =~ s/\\\n/ /g;  # Join continuation lines

    if ($content =~ /^[^:]+:\s*(.*)$/m) {
        my $deps_str = $1;
        @deps = split /\s+/, $deps_str;
        @deps = grep { $_ ne '' && -f $_ } @deps;  # Filter to existing files
    }

    return @deps;
}

sub write_makefile {
    my ($output_file) = @_;
    $output_file ||= 'Makefile.generated';

    open(my $fh, '>', $output_file) or die "Cannot write $output_file: $!";

    # Write header
    print $fh "# Generated Makefile from $makefile\n";
    print $fh "# Generated by smak-ninja\n\n";

    # Write command-line variable overrides first (if any)
    my @cmd_var_names = sort keys %cmd_vars;
    if (@cmd_var_names) {
        print $fh "# Command-line variable overrides\n";
        for my $var (@cmd_var_names) {
            my $value = $cmd_vars{$var};
            my $original = $MV{$var} // '';
            if ($original ne '' && $original ne $value) {
                print $fh "$var = $value  # was: $original\n";
            } else {
                print $fh "$var = $value\n";
            }
        }
        print $fh "\n";
    }

    # Write compiler variables first (these are most commonly modified)
    print $fh "# Compiler settings (modify these to change build mode)\n";
    my @compiler_vars = qw(CC CXX AR LD RANLIB);
    my $found_compiler = 0;
    for my $var (@compiler_vars) {
        next if exists $cmd_vars{$var};  # Skip if overridden on command line
        if (exists $MV{$var} && $MV{$var} ne '') {
            print $fh "$var = $MV{$var}\n";
            $found_compiler = 1;
        }
    }
    print $fh "\n" if $found_compiler;

    # Write other variables
    print $fh "# Other variables\n";
    for my $var (sort keys %MV) {
        next if $var eq 'ninja_required_version';  # Skip ninja-specific vars
        next if grep { $_ eq $var } @compiler_vars;  # Skip compiler vars (already written)
        next if exists $cmd_vars{$var};  # Skip command-line overrides (already written)
        my $value = $MV{$var};
        print $fh "$var = $value\n";
    }
    print $fh "\n";

    # Collect all targets (skip PHONY)
    my %all_targets;
    for my $key (keys %fixed_deps) {
        my ($file, $target) = split(/\t/, $key, 2);
        next if $target eq 'PHONY';  # Skip PHONY target
        $all_targets{$target} = $key;
    }
    for my $key (keys %pattern_deps) {
        my ($file, $target) = split(/\t/, $key, 2);
        next if $target eq 'PHONY';
        $all_targets{$target} = $key;
    }
    for my $key (keys %pseudo_deps) {
        my ($file, $target) = split(/\t/, $key, 2);
        next if $target eq 'PHONY';
        $all_targets{$target} = $key;
    }

    # Find or create 'all' target
    my $has_all = exists $all_targets{'all'};

    # Write default target
    print $fh "# Default target\n";
    if ($has_all) {
        print $fh ".DEFAULT_GOAL := all\n\n";
    } else {
        # Create 'all' target if it doesn't exist
        print $fh ".DEFAULT_GOAL := all\n\n";
        print $fh "# Default all target\n";
        print $fh "all:\n";
        print $fh "\t\@echo 'Build complete'\n\n";
    }

    # Write .PHONY declarations
    my @phony = sort keys %phony_targets;
    if (@phony) {
        print $fh "# Phony targets (always rebuild)\n";
        print $fh ".PHONY: " . join(' ', @phony) . "\n\n";
    }

    # Write rules
    print $fh "# Build rules\n";
    for my $target (sort keys %all_targets) {
        my $key = $all_targets{$target};

        # Get dependencies and rule
        my $deps_ref = $fixed_deps{$key} || $pattern_deps{$key} || $pseudo_deps{$key};
        my $rule = $fixed_rule{$key} || $pattern_rule{$key} || $pseudo_rule{$key};

        next unless $deps_ref;

        my @deps = @$deps_ref;

        # Convert $MV{VAR} back to $(VAR)
        my $deps_str = join(' ', @deps);
        $deps_str = format_output($deps_str);

        # Write target line
        print $fh "$target: $deps_str\n";

        # Write rule commands
        if ($rule && $rule =~ /\S/) {
            my $formatted_rule = format_output($rule);
            for my $cmd (split /\n/, $formatted_rule) {
                next unless $cmd =~ /\S/;
                print $fh "\t$cmd\n";
            }
        }

        print $fh "\n";
    }

    close($fh);
    print "Makefile written to: $output_file\n";
}

sub looks_phony {
    my ($target) = @_;
    # Skip special/meta targets
    return 1 if $target eq 'PHONY';
    return 1 if $target eq 'all';
    return 1 if $target =~ /^\.DEFAULT_GOAL/;
    # Skip targets that look like variables or directives
    return 1 if $target =~ /^\$/;
    # Skip targets with spaces (multi-file targets from meson)
    return 1 if $target =~ /\s/;
    # Skip paths that point outside the build directory
    return 1 if $target =~ /^\.\./;
    # Skip the ninja file itself and meson internals
    return 1 if $target =~ /\.ninja$/;
    if ($target =~ /^meson-/) {
	return 1 if $target !~ /\.dat$/;
    }
    
    return 0;
}

sub get_all_ninja_outputs {
    # Collect all output files from parsed ninja file
    my @outputs;
    my %seen;

    # Collect from fixed_deps (most common for ninja builds)
    for my $key (keys %fixed_deps) {
        my ($file, $target) = split(/\t/, $key, 2);
        next if looks_phony($target);
        # Add if not seen before
        unless ($seen{$target}++) {
            push @outputs, $target;
        }
    }

    # Collect from pattern_deps (rare for ninja, but check anyway)
    for my $key (keys %pattern_deps) {
        my ($file, $target) = split(/\t/, $key, 2);
        next if looks_phony($target);
        unless ($seen{$target}++) {
            push @outputs, $target;
        }
    }

    # Collect from pseudo_deps
    for my $key (keys %pseudo_deps) {
        my ($file, $target) = split(/\t/, $key, 2);
        next if looks_phony($target);
        unless ($seen{$target}++) {
            push @outputs, $target;
        }
    }

    return @outputs;
}

# Helper function to parse make/smak command line
sub parse_make_command {
    my ($cmd) = @_;

    # Check for shell operators that indicate a compound command
    # BUT skip operators inside quotes or backticks
    my $check_cmd = $cmd;
    # Remove single-quoted strings
    $check_cmd =~ s/'[^']*'//g;
    # Remove double-quoted strings (including those with backticks inside)
    $check_cmd =~ s/"[^"]*"//g;
    # Remove backtick strings
    $check_cmd =~ s/`[^`]*`//g;

    if ($check_cmd =~ /\s+(&&|\|\||;|\|)\s+/) {
        warn "DEBUG: Compound command detected with operator '$1', cannot parse as simple make\n" if $ENV{SMAK_DEBUG};
        # Return empty to signal this should be executed externally or handled specially
        return ('', '', ());
    }

    my $makefile = '';
    my $directory = '';
    my @targets;
    my %var_assignments;

    # Tokenize command line respecting quotes
    my @parts;
    my $pos = 0;
    my $len = length($cmd);
    while ($pos < $len) {
        # Skip whitespace
        if (substr($cmd, $pos, 1) =~ /\s/) {
            $pos++;
            next;
        }

        my $start = $pos;
        my $in_quote = '';

        # Parse a token
        while ($pos < $len) {
            my $char = substr($cmd, $pos, 1);

            if ($in_quote) {
                if ($char eq $in_quote) {
                    $in_quote = '';
                }
                $pos++;
            } elsif ($char eq '"' || $char eq "'" || $char eq '`') {
                $in_quote = $char;
                $pos++;
            } elsif ($char =~ /\s/) {
                last;
            } else {
                $pos++;
            }
        }

        push @parts, substr($cmd, $start, $pos - $start) if $pos > $start;
    }

    # Skip the command itself (make/smak/path)
    shift @parts;

    # Parse arguments
    for (my $i = 0; $i < @parts; $i++) {
        if ($parts[$i] eq '-f' && $i + 1 < @parts) {
            $makefile = $parts[$i + 1];
            $i++;  # Skip next arg
        } elsif ($parts[$i] eq '-C' && $i + 1 < @parts) {
            $directory = $parts[$i + 1];
            $i++;  # Skip next arg
        } elsif ($parts[$i] =~ /^-/) {
            # Skip other options
            # Handle options that take arguments
            if ($parts[$i] =~ /^-(I|j|l|o|W)$/ && $i + 1 < @parts) {
                $i++;  # Skip option argument
            }
        } elsif ($parts[$i] =~ /^([A-Za-z_][A-Za-z0-9_]*)=(.*)$/) {
            # Variable assignment (VAR=value)
            # Store for the caller to set in %MV
            my ($var, $val) = ($1, $2);
            # Remove surrounding quotes from value if present
            if ($val =~ /^"(.*)"$/ || $val =~ /^'(.*)'$/) {
                $val = $1;
            }
            $var_assignments{$var} = $val;
            next;
        } else {
            # It's a target
            push @targets, $parts[$i];
        }
    }

    return ($makefile, $directory, \%var_assignments, @targets);
}

# Helper function to get first target from a makefile
sub get_first_target {
    my ($mf) = @_;

    # The parser records make's default goal; the hash walk below is in
    # random order (a `-C sub` sub-make built `out/x.d` instead of `all`)
    return $default_target if defined $default_target && $default_target ne '';

    # Look for first non-special target in this makefile
    for my $key (keys %fixed_deps) {
        if ($key =~ /^\Q$mf\E\t(.+)$/) {
            my $tgt = $1;
            # Skip special targets that start with .
            next if $tgt =~ /^\./;
            return $tgt;
        }
    }

    # Try pseudo targets
    for my $key (keys %pseudo_deps) {
        if ($key =~ /^\Q$mf\E\t(.+)$/) {
            my $tgt = $1;
            next if $tgt =~ /^\./;
            return $tgt;
        }
    }

    return undef;
}

# Expand a dependency word: $MV{VAR} references, and then -- only when a
# function call such as $(shell ...) is left -- the full expand_vars, so a
# recursively-expanded variable like dnsmasq's `sum?=$(shell ...)` is not
# split into bogus words by the caller.
sub expand_dep_text {
    my ($d) = @_;
    while ($d =~ /\$MV\{([^}]+)\}/) {
        my $var = $1;
        my $val = mv_ref_value($var);
        $d =~ s/\$MV\{\Q$var\E\}/$val/;
    }
    $d = expand_vars($d) if $d =~ /\$[({]/;   # $(fn ...) or ${VAR}
    return $d;
}

# Check if a target needs rebuilding based on timestamp comparison
# Returns 1 if target needs rebuilding, 0 if up-to-date
# $? : prerequisites newer than the target (all of them if the target is
# missing).  With $include_pending, prerequisites that are queued or running
# in this build count too (the job-master expands recipes before building).
sub newer_prereqs {
    my ($target, $deps, $dir, $include_pending) = @_;
    $dir //= '.';
    my $path = sub { my $p = shift; $p =~ m{^/} ? $p : "$dir/$p" };
    my @t = Time::HiRes::stat($path->($target));
    return grep { !/dirstamp$/ } @$deps unless @t;
    my @out;
    for my $d (@$deps) {
        next if $d =~ /dirstamp$/;
        my @st = Time::HiRes::stat($path->(resolve_vpath($d, $dir)));
        if (!@st || $st[9] > $t[9]
            || ($include_pending && exists $in_progress{$d} && $in_progress{$d} ne 'done')) {
            push @out, $d;
        }
    }
    return @out;
}

# Targets needs_rebuild found out of date only because a prerequisite will be
# remade: make decides after remaking it, by the times (see job_up_to_date)
our %rebuild_via_deps;

# After its prerequisites were made: does the job's target exist and is no
# prerequisite missing, phony or newer?
our %relayed_phony;   # .PHONY targets of relayed sub-makes (their makefile's, not ours)
sub job_up_to_date {
    my ($job) = @_;
    my $base = $job->{from_child} ? ($job->{exec_dir} // $job->{dir} // '.') : ($job->{dir} // '.');
    my $path = sub { $_[0] =~ m{^/} ? $_[0] : "$base/$_[0]" };
    my @t = Time::HiRes::stat($path->($job->{target}));
    return 0 unless @t;
    for my $d (@{$job->{deps} || []}) {
        next if !defined $d || $d eq '';
        return 0 if is_declared_phony($d) || $relayed_phony{$d};
        my @st = Time::HiRes::stat($path->($d));
        return 0 if !@st || $st[9] > $t[9];
    }
    return 1;
}

sub needs_rebuild {
    my ($target, $visited) = @_;
    $visited ||= {};
    delete $rebuild_via_deps{$target};

    # Prevent infinite recursion on circular dependencies
    return 0 if $visited->{$target};
    $visited->{$target} = 1;

    # If target doesn't exist (here or through VPATH), it needs to be built
    my $target_file = $target;
    $target_file = resolve_vpath($target, Cwd::getcwd()) unless -e $target_file;
    return 1 unless -e $target_file;

    # Check if target or any dependency is manually marked dirty
    if (exists $Smak::dirty_files{$target}) {
        warn "DEBUG: Target '$target' is marked dirty, needs rebuild\n" if $ENV{SMAK_DEBUG};
        return 1;
    }

    # Get target's modification time
    my $target_mtime = (Time::HiRes::stat($target_file))[9];
    return 1 unless defined $target_mtime;

    # Find target's dependencies and rule
    my $key = "$makefile\t$target";
    my @deps;

    if (exists $fixed_deps{$key}) {
        @deps = @{$fixed_deps{$key} || []};
    } elsif (exists $pattern_deps{$key}) {
        @deps = @{$pattern_deps{$key} || []};
    } elsif (exists $pseudo_deps{$key}) {
        @deps = @{$pseudo_deps{$key} || []};
    }

    # GNU make: a target with deps but no recipe is never out-of-date.
    # The dep line only establishes ordering, not a rebuild trigger.
    my $has_rule = (exists $fixed_rule{$key} && defined $fixed_rule{$key} && $fixed_rule{$key} =~ /\S/);
    unless ($has_rule) {
        # Check pattern/suffix rules too
        $has_rule = (exists $pattern_rule{$key} && defined $pattern_rule{$key} && $pattern_rule{$key} =~ /\S/);
    }
    unless ($has_rule) {
        # No explicit recipe: the recipe comes from a suffix or pattern rule,
        # and that rule's source ($<) is a prerequisite too, e.g.
        # `foo.o: foo.h` plus `.c.o:` or `%.o: %.c` must notice foo.c changes.
        my @implicit = implicit_rule_prereqs($target, 1);
        if (@implicit) {
            $has_rule = 1;
            for my $p (@implicit) {
                push @deps, $p unless grep { $_ eq $p } @deps;
            }
        }
    }
    # A pattern rule with a recipe and no normal prerequisites supplies the
    # recipe too (verilated.mk: `%.a: | %.verilator_deplist.tmp` for
    # `Vtop__ALL.a: $(VK_OBJS)`); without it the archive was "never out of
    # date", so a remade or missing object never got into it.
    $has_rule ||= pattern_recipe_without_prereqs($target) unless $has_rule;
    if (!$has_rule && @deps) {
        # Has deps but no recipe — can't be out-of-date
        return 0;
    }

    # Expand variables in dependencies the same way build_target does, so
    # functions such as $(shell ...) inside recursively-expanded variables
    # are evaluated instead of being split into bogus words.
    @deps = map {
        my $dep = expand_vars(format_output($_));
        # If expansion resulted in multiple space-separated values, split them
        if ($dep =~ /\s/) {
            split /\s+/, $dep;
        } else {
            $dep;
        }
    } @deps;
    # Flatten and filter empty strings
    @deps = grep { $_ ne '' } @deps;

    # Apply vpath resolution to dependencies (same as build_target does)
    use Cwd 'getcwd';
    my $cwd = getcwd();
    @deps = map { resolve_vpath($_, $cwd) } @deps;

    # Check if any dependency is newer than target or marked dirty
    for my $dep (@deps) {
        # Skip .PHONY and other special targets
        next if $dep =~ /^\.PHONY$/;

        # If dependency is a phony target, always rebuild (like "force")
        # Check if $dep appears in .PHONY dependencies
        my $phony_key = "$makefile\t.PHONY";
        if (exists $pseudo_deps{$phony_key}) {
            my @phony_targets_list = @{$pseudo_deps{$phony_key} || []};
            if (grep { $_ eq $dep } @phony_targets_list) {
                warn "DEBUG: Dependency '$dep' is phony, forcing rebuild of '$target'\n" if $ENV{SMAK_DEBUG};
                return 1;
            }
        }

        # Skip ignored files
        if (exists $Smak::ignored_files{$dep}) {
            warn "DEBUG: Dependency '$dep' is ignored, skipping timestamp check\n" if $ENV{SMAK_DEBUG};
            next;
        }

        # Check if dependency is marked dirty
        if (exists $Smak::dirty_files{$dep}) {
            warn "DEBUG: Dependency '$dep' of '$target' is marked dirty, needs rebuild\n" if $ENV{SMAK_DEBUG};
            return 1;
        }

        # If dependency doesn't exist, target needs rebuild (unless it is an
        # intermediate file whose sources are older than the target)
        unless (-e $dep) {
            next if missing_intermediate_ok($dep, $target_mtime, $visited);
            return 1;
        }

        # Recursively check if dependency itself needs rebuilding
        # This handles transitive dirty dependencies (e.g., A depends on B, B depends on dirty C)
        if (needs_rebuild($dep, $visited)) {
            warn "DEBUG: Dependency '$dep' of '$target' needs rebuild (recursive check), so '$target' needs rebuild too\n" if $ENV{SMAK_DEBUG};
            $rebuild_via_deps{$target} = 1;
            return 1;
        }

        # Compare modification times
        my $dep_mtime = (Time::HiRes::stat($dep))[9];
        return 1 if $dep_mtime > $target_mtime;
    }

    # Target is up-to-date
    return 0;
}


# GNU make intermediate files: a file made only through an implicit rule
# chain and never mentioned in the makefile (redis tests/modules: basics.so
# from basics.xo from basics.c). A missing one does not make its target out
# of date while the chain's sources are older, and the ones this run made
# are deleted at the end (`rm basics.xo ...`). .SECONDARY (all, or listed),
# .PRECIOUS and .NOTINTERMEDIATE keep them.

sub is_mentioned {
    my ($name) = @_;
    unless ($mentioned_built) {
        %mentioned_files = ();
        for my $h (\%fixed_deps, \%pseudo_deps, \%fixed_order_only) {
            for my $k (keys %$h) {
                my ($t) = $k =~ /\t(.*)$/ or next;
                for my $w ($t, map { defined $_ ? $_ : () } @{ref $h->{$k} ? $h->{$k} : []}) {
                    my $x = $w =~ /\$/ ? expand_dep_text($w) : $w;
                    for my $n (split ' ', $x) {
                        $n =~ s{^(?:\./)+(?=.)}{};
                        $mentioned_files{$n} = 1;
                    }
                }
            }
        }
        $mentioned_built = 1;
    }
    (my $n = $name) =~ s{^(?:\./)+(?=.)}{};
    return $mentioned_files{$n} ? 1 : 0;
}

# .DELETE_ON_ERROR: a target whose recipe failed after changing it (it is
# there and its time is not the one from before the recipe) is deleted, as
# make does: "*** Deleting file 'X'". Not .PHONY or .PRECIOUS ones.
our %recipe_pre_mtime;
sub file_mtime {
    my @st = Time::HiRes::stat($_[0]);
    return @st ? $st[9] : -1;
}
sub note_recipe_start {
    my ($t) = @_;
    $recipe_pre_mtime{$t} = file_mtime($t);
}
sub delete_on_error {
    my ($t, $path, $before) = @_;
    $path //= $t;
    $before //= $recipe_pre_mtime{$t};
    return '' unless defined $before;
    return '' unless special_target_covers('.DELETE_ON_ERROR', $t, 1);
    return '' if is_declared_phony($t) || special_target_covers('.PRECIOUS', $t, 0);
    return '' unless -f $path;
    return '' if file_mtime($path) == $before;
    unlink $path or return '';
    return "$MKP: *** Deleting file '$t'\n";
}

# Does special target $special (.SECONDARY, .PRECIOUS ...) cover $name?
sub special_target_covers {
    my ($special, $name, $empty_means_all) = @_;
    my $found = 0;
    for my $key (grep { /\t\Q$special\E$/ } keys %pseudo_deps) {
        $found = 1;
        my @w = map { split ' ', expand_dep_text($_) } @{$pseudo_deps{$key} || []};
        return 1 if !@w && $empty_means_all;
        for my $w (@w) {
            if ($w =~ /%/) {
                (my $re = quotemeta $w) =~ s/\\%/.*/;
                return 1 if $name =~ /^$re$/;
            } elsif ($w eq $name) {
                return 1;
            }
        }
    }
    return 0;
}

sub is_intermediate_candidate {
    my ($name) = @_;
    return 0 if !defined $name || $name eq '' || is_mentioned($name);
    return 0 if special_target_covers('.SECONDARY', $name, 1)
             || special_target_covers('.PRECIOUS', $name, 0)
             || special_target_covers('.NOTINTERMEDIATE', $name, 1)
             || is_declared_phony($name);
    my @m = find_matching_patterns($name);
    # A target of a multi-target pattern rule is kept when one of the files
    # made with it is mentioned (iverilog: `sdf_parse%c sdf_parse%h:
    # sdf_parse%y`, sdf_parse.h a prerequisite, sdf_parse.c not)
    for my $m (@m) {
        my ($pkey, $stem) = @$m;
        for my $sib (@{$multi_output_siblings{$pkey} || []}) {
            (my $f = $sib) =~ s/%/$stem/g;
            return 0 if $f ne $name && is_mentioned($f);
        }
    }
    return (@m || can_build_from_suffix_rule($name, $makefile)) ? 1 : 0;
}

# A missing prerequisite that is an intermediate file does not make a target
# with mtime $target_mtime out of date when its implicit rule's sources exist
# and are no newer (and need nothing themselves).
# True if a pattern rule matching $target has a recipe and a variant with no
# normal prerequisites (order-only ones aside): it applies to any target.
sub pattern_recipe_without_prereqs {
    my ($target) = @_;
    for my $m (find_matching_patterns($target)) {
        my $pkey = $m->[0];
        my $rules = $pattern_rule{$pkey};
        my @rules = ref($rules) eq 'ARRAY' ? @$rules : ($rules // '');
        my $deps = $pattern_deps{$pkey} || [];
        my @variants = (@$deps && ref($deps->[0]) eq 'ARRAY') ? @$deps : ($deps);
        for my $vi (0 .. $#rules) {
            next unless ($rules[$vi] // '') =~ /\S/;
            my $v = $variants[$vi] || [];
            return 1 unless grep { $_ ne '' } @$v;
        }
    }
    return 0;
}

sub missing_intermediate_ok {
    my ($dep, $target_mtime, $visited) = @_;
    return 0 unless is_intermediate_candidate($dep);
    my @src = implicit_rule_prereqs($dep);
    return 0 unless @src;
    for my $s (@src) {
        my @st = Time::HiRes::stat($s);
        return 0 if !@st || $st[9] > $target_mtime;
        return 0 if needs_rebuild($s, $visited);
    }
    return 1;
}

# -j: intermediate files queued for this build (target => [path, name, dir]),
# deleted by the job-master when the build is done.
our %intermediate_jobs;

sub remove_intermediate_jobs {
    my ($sock) = @_;
    my %by_dir;
    for my $t (sort keys %intermediate_jobs) {
        my ($path, $name, $dir) = @{$intermediate_jobs{$t}};
        next unless $Smak::completed_targets{$t} && -e $path;
        unshift @{$by_dir{$dir}}, [$path, $name];   # make lists them newest first
    }
    %intermediate_jobs = ();
    for my $dir (sort keys %by_dir) {
        my @f = @{$by_dir{$dir}};
        unless ($silent_mode) {
            my $line = "rm " . join(' ', map { $_->[1] } @f);
            if ($sock && defined fileno($sock)) { print $sock "OUTPUT $line\n"; }
            else { print "$line\n"; }
        }
        unlink map { $_->[0] } @f;
    }
}

# Delete the intermediate files this process made, as make does at its end.
sub remove_made_intermediates {
    my @made = reverse grep { -e $_->[0] } @intermediates_made;   # newest first, as make
    @intermediates_made = ();
    return if !@made || $dry_run_mode;
    print "rm " . join(' ', map { $_->[1] } @made) . "\n" unless $silent_mode;
    STDOUT->flush();
    unlink map { $_->[0] } @made;
}

# Prerequisites contributed by the implicit rule that would build $target:
# the first suffix rule whose source exists, else the first pattern-rule
# variant whose prerequisites all exist.  Mirrors build_target's lookup.
# With $chain, a prerequisite may also be a missing intermediate file whose
# own implicit sources exist (it was deleted after the last build).
sub implicit_rule_prereqs {
    my ($target, $chain) = @_;
    use Cwd 'getcwd';
    my $cwd = getcwd();
    my $usable = sub {
        my ($f) = @_;
        return 1 if -e ($f =~ m{^/} ? $f : "$cwd/$f");
        return $chain && is_intermediate_candidate($f) && implicit_rule_prereqs($f) ? 1 : 0;
    };
    if ($target =~ /^(.+)(\.[^.\/]+)$/) {
        my ($base, $target_suffix) = ($1, $2);
        for my $source_suffix (@suffixes) {
            next if $source_suffix eq $target_suffix;
            next unless exists $suffix_rule{"$makefile\t$source_suffix\t$target_suffix"};
            my $source = resolve_vpath("$base$source_suffix", $cwd);
            return ($source) if $usable->($source);
        }
    }
    for my $match (find_matching_patterns($target)) {
        my ($pkey, $stem) = @$match;
        my $rules_ref = $pattern_rule{$pkey};
        my $deps_ref = $pattern_deps{$pkey};
        my @rules = ref($rules_ref) eq 'ARRAY' ? @$rules_ref : ($rules_ref);
        my @deps_list = (ref($deps_ref) eq 'ARRAY' && ref($deps_ref->[0]) eq 'ARRAY')
            ? @$deps_ref : ([ref($deps_ref) eq 'ARRAY' ? @$deps_ref : ()]);
        for (my $i = 0; $i < @rules; $i++) {
            next unless defined $rules[$i] && $rules[$i] =~ /\S/;
            my @d = map { my $x = $_; $x =~ s/%/$stem/g; resolve_vpath($x, $cwd) }
                    @{ $deps_list[$i] || [] };
            next unless @d;
            return @d unless grep { !$usable->($_) } @d;
        }
    }
    return ();
}

sub can_build_from_suffix_rule {
    my ($target, $makefile, $visited) = @_;
    $visited ||= {};

    # Avoid infinite recursion
    return 0 if $visited->{$target};
    $visited->{$target} = 1;

    # Extract base and target suffix
    if ($target =~ /^(.+)(\.[^.\/]+)$/) {
        my $base = $1;
        my $target_suffix = $2;

        # Try each source suffix to see if we can build this target
        for my $source_suffix (@suffixes) {
            next if $source_suffix eq $target_suffix;

            my $suffix_key = "$makefile\t$source_suffix\t$target_suffix";
            if (exists $suffix_rule{$suffix_key}) {
                my $source = "$base$source_suffix";

                # Check if source exists via VPATH
                use Cwd 'getcwd';
                my $cwd = getcwd();
                # resolve_vpath gives an absolute path or one relative to the
                # cwd (as make's: `-f build/Makefile` looks in the cwd)
                my $resolved = resolve_vpath($source, $cwd);
                my $source_path = $resolved =~ m{^/} ? $resolved : "$cwd/$resolved";

                if (-f $source_path) {
                    # Source file exists, we can build target
                    return 1;
                }

                # Recursively check if source can be built via suffix rules
                if (can_build_from_suffix_rule($source, $makefile, $visited)) {
                    # Source can be built, so target can be built
                    return 1;
                }
            }
        }
    }

    return 0;
}

sub preprocess_automake_suffix_rule {
    my ($rule, $target) = @_;

    warn "DEBUG[preprocess]: Input rule:\n$rule\n" if $ENV{SMAK_DEBUG};

    # Calculate depbase: target (e.g. src/sem.o) -> src/.deps/sem
    # This mimics automake's
    #   depbase=`echo $@ | sed 's|[^/]*$|$(DEPDIR)/&|;s|\.o$||'`
    # Only that exact form is rewritten; any other depbase=`...` runs as written.
    return $rule unless $rule =~ m{depbase=`echo\s+\S+\s*\|\s*sed\s+(['"])s\|\[\^/\]\*\$\|([^|/&]+)/&\|;s\|\\\.(l?o|obj)\$\|\|\1`};
    my ($depdir, $ext) = ($2, $3);
    my $depbase = $target;
    $depbase =~ s|([^/]*)$|$depdir/$1|;   # Add $(DEPDIR)/ before filename
    $depbase =~ s|\.\Q$ext\E$||;          # Remove the object extension

    warn "DEBUG[preprocess]: Calculated depbase='$depbase'\n" if $ENV{SMAK_DEBUG};

    # Replace all $depbase references with the calculated value (both $ and $$ forms)
    $rule =~ s/\$\$depbase/$depbase/g;  # Replace $$depbase
    $rule =~ s/\$depbase/$depbase/g;     # Replace $depbase

    # Remove the depbase assignment line (we've calculated it in Perl)
    $rule =~ s/depbase=`[^`]+`;\s*//g;

    # Split && into separate lines so each command executes independently
    $rule =~ s/\s*&&\s*/\n/g;

    warn "DEBUG[preprocess]: Output rule:\n$rule\n" if $ENV{SMAK_DEBUG};

    return $rule;
}

sub builtin_mv {
    my ($source, $dest) = @_;

    warn "DEBUG[builtin_mv]: Moving '$source' to '$dest'\n" if $ENV{SMAK_DEBUG};

    # In dry-run mode, skip the actual move but return success
    if ($dry_run_mode) {
        warn "DEBUG[builtin_mv]: Dry-run mode - skipping actual move\n" if $ENV{SMAK_DEBUG};
        return 1;
    }

    # Perform the move operation
    use File::Copy;
    unless (move($source, $dest)) {
        warn "$MKP: mv: cannot move '$source' to '$dest': $!\n";
        return 0;
    }

    # If this is a .Tpo -> .Po move, we could parse the .Po file here
    # to discover additional dependencies (future enhancement)
    if ($dest =~ /\.Po$/) {
        warn "DEBUG[builtin_mv]: Dependency file created: $dest\n" if $ENV{SMAK_DEBUG};
        # TODO: Parse .Po file and update dependency tracking
    }

    return 1;
}

sub builtin_rm {
    my (@files_and_opts) = @_;

    warn "DEBUG[builtin_rm]: rm @files_and_opts\n" if $ENV{SMAK_DEBUG};

    # In dry-run mode, skip the actual removal but return success
    if ($dry_run_mode) {
        warn "DEBUG[builtin_rm]: Dry-run mode - skipping actual removal\n" if $ENV{SMAK_DEBUG};
        return 1;
    }

    # Parse options
    my $force = 0;
    my $recursive = 0;
    my @files;

    for my $arg (@files_and_opts) {
        if ($arg eq '-f') {
            $force = 1;
        } elsif ($arg eq '-r' || $arg eq '-R') {
            $recursive = 1;
        } elsif ($arg eq '-rf' || $arg eq '-fr' || $arg eq '-Rf' || $arg eq '-fR') {
            $force = 1;
            $recursive = 1;
        } elsif ($arg !~ /^-/) {
            # Expand glob patterns
            my @expanded = glob($arg);
            if (@expanded) {
                push @files, @expanded;
            } elsif (!$force) {
                # If glob didn't match and not forced, treat as literal filename
                push @files, $arg;
            }
        }
    }

    # Remove files
    for my $file (@files) {
        if (-e $file || -l $file) {   # -l: a dangling symlink
            if (-d $file) {
                if ($recursive) {
                    use File::Path 'remove_tree';
                    remove_tree($file, {error => \my $err});
                    if (@$err && !$force) {
                        warn "$MKP: rm: cannot remove '$file': $!\n";
                        return 0 unless $force;
                    }
                } elsif (!$force) {
                    warn "$MKP: rm: cannot remove '$file': Is a directory\n";
                    return 0;
                }
            } else {
                unless (unlink($file)) {
                    if (!$force) {
                        warn "$MKP: rm: cannot remove '$file': $!\n";
                        return 0;
                    }
                }
            }
        } elsif (!$force && -e $file) {
            warn "$MKP: rm: cannot remove '$file': No such file or directory\n";
            return 0;
        }
    }

    return 1;
}

# Check if a prerequisite can be built (has a fixed rule, or matches a
# pattern rule whose own prerequisites exist on disk).  Used during pattern
# rule variant selection so that variants with buildable prerequisites are
# preferred over variants whose prerequisites are absent.
sub prereq_can_be_built {
    my ($prereq) = @_;

    # Check fixed rules (keys are "Makefile\tTARGET")
    my $fk = "$makefile\t$prereq";
    return 1 if exists $fixed_rule{$fk} && $fixed_rule{$fk} =~ /\S/;

    # Check pattern rules — only return true if the matched pattern rule's
    # own prerequisites all exist on disk.  This prevents overly generic
    # patterns like %.cc from making every .cc file appear buildable.
    for my $pk (keys %pattern_rule) {
        if ($pk =~ /^([^\t]+)\t(.+)$/) {
            my $pp = $2;
            my $pp_re = quotemeta($pp);
            $pp_re =~ s/\\%/(.*)/g;
            if ($prereq =~ /^$pp_re$/) {
                my $stem = $1;
                my $deps_ref = $pattern_deps{$pk};
                next unless $deps_ref;
                my @pdeps = ref($deps_ref->[0]) eq 'ARRAY' ? @{$deps_ref->[0]} : @$deps_ref;
                my $all_ok = 1;
                for my $pd (@pdeps) {
                    my $expanded = $pd;
                    $expanded =~ s/%/$stem/g;
                    # Expand $MV{VAR} references
                    while ($expanded =~ /\$MV\{([^}]+)\}/) {
                        my $var = $1;
                        my $val = $MV{$var} // '';
                        $expanded =~ s/\$MV\{\Q$var\E\}/$val/;
                    }
                    my $dep_path = $expanded;
                    unless (-e $dep_path) {
                        use Cwd 'getcwd';
                        my $cwd = getcwd();
                        my $resolved = resolve_vpath($expanded, $cwd);
                        my $resolved_path = $resolved =~ m{^/} ? $resolved : "$cwd/$resolved";
                        unless (-e $resolved_path) {
                            $all_ok = 0;
                            last;
                        }
                    }
                }
                return 1 if $all_ok;
            }
        }
    }
    return 0;
}

# Whether building $t would start a command (for the job-master path, which
# runs the prerequisites elsewhere): a non-empty recipe of a missing, stale
# or phony target here or below. A target with no explicit rule that is
# missing may be made by an implicit rule: counted as running.
sub will_run_commands {
    my ($t, $seen) = @_;
    return 0 if $seen->{$t}++;
    my $key = "$makefile\t$t";
    my $phony = is_declared_phony($t);
    if (!exists $fixed_rule{$key} && !exists $fixed_deps{$key}) {
        return (!-e $t && !$phony) ? 1 : 0;
    }
    my $rule = $fixed_rule{$key} // '';
    return 1 if $rule =~ /\S/ && ($phony || !-e $t || needs_rebuild($t));
    for my $d (map { split ' ' } @{$fixed_deps{$key} || []}) {
        return 1 if will_run_commands($d, $seen);
    }
    return 0;
}

# -k: a target that failed, or whose prerequisite did, is not remade; one
# that depends on it then fails too (without a message of its own).
our %kg_failed;
our $needed_by;   # the target whose prerequisite is being made
our $NOT_REMADE = "\0not remade\n";

# Build $t for -k: a failure's message is printed now, and false returned.
sub keep_going_build {
    my ($t, $visited, $depth) = @_;
    return 1 if eval { build_target($t, $visited, $depth); 1 };
    my $err = $@;
    STDOUT->flush();   # what was printed before comes first, as from make
    print STDERR $err unless $err eq $NOT_REMADE;
    $kg_failed{$t} = 1;
    return 0;
}

sub build_target {
    my ($target, $visited, $depth) = @_;
    $visited ||= {};
    $depth ||= 0;
    die $NOT_REMADE if $kg_failed{$target};   # -k: it failed already

    # FIRST: Skip source control files entirely (prevents infinite recursion)
    # Check for ,v suffix (RCS) or other source control patterns
    for my $ext (keys %source_control_extensions) {
        if ($target =~ /\Q$ext\E/) {
            warn "DEBUG: Skipping source control file '$target' (contains $ext)\n" if $ENV{SMAK_DEBUG};
            return;
        }
    }

    # Check for source control directory recursion (RCS/RCS/, SCCS/SCCS/, s.s., etc.)
    if (has_source_control_recursion($target)) {
        warn "DEBUG: Skipping recursive source control path '$target'\n" if $ENV{SMAK_DEBUG};
        return;
    }

    # Skip inactive implicit rule patterns (e.g., RCS/SCCS if not present in project)
    # This prevents infinite loops and wasted processing for patterns that don't exist
    if (is_inactive_pattern($target)) {
        return;
    }

    # Prevent infinite recursion
    if ($depth > 100) {
        warn "Warning: Maximum recursion depth (100) reached building '$target' in $makefile\n";
        warn "         This may indicate a circular dependency or overly deep dependency chain.\n";
        return;
    }

    # Track visited targets per makefile AND directory to handle same target names in different directories
    # Using cwd in the key ensures that "Makefile\tall" in the root is different from "Makefile\tall" in subdirs
    use Cwd 'getcwd';
    my $cwd_for_visit = getcwd();
    my $visit_key = "$cwd_for_visit\t$makefile\t$target";
    if ($visited->{$visit_key}) {
        return;
    }
    $visited->{$visit_key} = 1;

    # Early exit for files in ignored directories (e.g., /usr/include, /usr/local/include)
    # Check entire directories instead of individual files for efficiency
    if (my $ignored_dir = is_ignored_dir($target)) {
        warn "DEBUG[" . __LINE__ . "]:   File '$target' is in ignored directory '$ignored_dir'\n" if ($ENV{SMAK_DEBUG} || 0) >= 2;
        # Check if the directory itself has been modified
        if (exists $ignore_dir_mtimes{$ignored_dir}) {
            my $current_mtime = (stat($ignored_dir))[9];
            if (defined $current_mtime && $current_mtime == $ignore_dir_mtimes{$ignored_dir}) {
                # Directory unchanged, skip this file entirely
                warn "DEBUG[" . __LINE__ . "]:   Skipping - directory unchanged (mtime=$current_mtime)\n" if ($ENV{SMAK_DEBUG} || 0) >= 2;
                return;
            } else {
                # Directory changed - update cache and continue processing
                warn "WARNING: Ignored directory '$ignored_dir' has changed (rebuilding dependencies)\n";
                $ignore_dir_mtimes{$ignored_dir} = $current_mtime if defined $current_mtime;
            }
        } else {
            # Directory not in cache - skip file anyway (system directory)
            warn "DEBUG[" . __LINE__ . "]:   Skipping - directory not cached (assuming system directory)\n" if ($ENV{SMAK_DEBUG} || 0) >= 2;
            return;
        }
    }

    # Early exit for system headers and external dependencies
    # If a file exists on disk, is an absolute path (system header), and has no explicit rule,
    # skip all the expensive processing (pattern matching, variable expansion, etc.)
    my $key = "$makefile\t$target";
    if ($target =~ m{^/} && -e $target &&
        !exists $fixed_deps{$key} && !exists $pattern_deps{$key} && !exists $pseudo_deps{$key}) {
        warn "DEBUG[" . __LINE__ . "]: Skipping system dependency '$target' (exists, no rule)\n" if $ENV{SMAK_DEBUG};
        return;
    }

    # Debug: show what we're building
    warn "DEBUG[" . __LINE__ . "]: Building target '$target' (depth=$depth, makefile=$makefile)\n" if $ENV{SMAK_DEBUG};

    my @deps;
    my $rule = '';
    my $stem = $static_stem{"$makefile\t$target"} // '';  # Track stem for $* automatic variable
    my $matched_pkey;  # Track matched pattern key for multi-output sibling detection
    my $matched_pvariant = 0;
    my $suffix_source = '';  # Track source file for suffix rules ($< in .c.o:)

    # Helper function to find a rule key by trying variable expansion
    # Needed because rules are stored with unexpanded variables like $(EXEEXT)
    my $find_rule_key = sub {
        my ($hash_ref, $target_key) = @_;

        # Try exact match first
        return $target_key if exists $hash_ref->{$target_key};

        # Try expanding variables in stored keys
        for my $stored_key (keys %$hash_ref) {
            # Only check keys from the same makefile
            next unless $stored_key =~ /^\Q$makefile\E\t(.+)$/;
            my $stored_target = $1;

            # Expand variables in the stored target name
            # First convert $(VAR) to $MV{VAR}, then expand $MV{VAR} references
            my $expanded = $stored_target;
            $expanded = transform_make_vars($expanded);
            # Expand $MV{VAR} references recursively
            while ($expanded =~ /\$MV\{([^}]+)\}/) {
                my $var = $1;
                my $val = $MV{$var} // '';
                $expanded =~ s/\$MV\{\Q$var\E\}/$val/;
            }

            # If expanded form matches the target, return the original stored key
            if ($expanded eq $target) {
                warn "DEBUG[" . __LINE__ . "]: Matched rule key '$stored_key' (expands to '$expanded') for target '$target'\n" if $ENV{SMAK_DEBUG};
                return $stored_key;
            }
        }

        return undef;
    };

    # Find target in fixed, pattern, or pseudo rules
    my $matched_key = $find_rule_key->(\%fixed_deps, $key);
    my @order_only_prereqs;  # Order-only prerequisites (checked for existence but not timestamps)
    if ($matched_key) {
        @deps = @{$fixed_deps{$matched_key} || []};
        @order_only_prereqs = @{$fixed_order_only{$matched_key} || []};
        $rule = $fixed_rule{$matched_key} || '';
        warn "DEBUG[" . __LINE__ . "]: Matched fixed rule key='$matched_key' for target='$target'\n" if $ENV{SMAK_DEBUG};

        # If fixed rule has no command, try to find suffix rule or pattern rule
        # Try suffix rules FIRST so that Makefile suffix rules take precedence over built-in pattern rules
        if (!$rule || $rule !~ /\S/) {
            # Try suffix rules first
            # This is needed when .deps/*.Po files define dependencies but no rule
            # and ensures Makefile suffix rules override built-in pattern rules
            warn "DEBUG[" . __LINE__ . "]: No rule found in fixed_rule, trying suffix rules for '$target'\n" if $ENV{SMAK_DEBUG};
            if ($target =~ /^(.+)(\.[^.\/]+)$/) {
                my $base = $1;
                my $target_suffix = $2;
                warn "DEBUG[" . __LINE__ . "]:   base='$base', target_suffix='$target_suffix'\n" if $ENV{SMAK_DEBUG};
                warn "DEBUG[" . __LINE__ . "]:   suffixes: @suffixes\n" if $ENV{SMAK_DEBUG};

                for my $source_suffix (@suffixes) {
                    next if $source_suffix eq $target_suffix;

                    my $suffix_key = "$makefile\t$source_suffix\t$target_suffix";
                    warn "DEBUG[" . __LINE__ . "]:   trying suffix_key='$suffix_key'\n" if $ENV{SMAK_DEBUG};
                    if (exists $suffix_rule{$suffix_key}) {
                        warn "DEBUG[" . __LINE__ . "]:     suffix rule exists!\n" if $ENV{SMAK_DEBUG};
                        my $source = "$base$source_suffix";
                        use Cwd 'getcwd';
                        my $cwd = getcwd();
                        my $resolved_source = resolve_vpath($source, $cwd);
                        warn "DEBUG[" . __LINE__ . "]:     source='$source', resolved='$resolved_source'\n" if $ENV{SMAK_DEBUG};

                        # Check if source file exists
                        # resolve_vpath already returns a path relative to cwd, so check it directly
                        warn "DEBUG[" . __LINE__ . "]:     checking existence of '$resolved_source'\n" if $ENV{SMAK_DEBUG};

                        # Source file can be used if it exists OR can be built via another suffix rule
                        my $source_exists = -f $resolved_source;
                        my $source_can_build = !$source_exists && can_build_from_suffix_rule($source, $makefile);

                        if ($source_exists || $source_can_build) {
                            $stem = $base;
                            $suffix_source = $source;  # Save source for $< expansion
                            warn "DEBUG[" . __LINE__ . "]:   Set suffix_source='$suffix_source' for suffix rule\n" if $ENV{SMAK_DEBUG};
                            # Keep existing deps from .deps/*.Po, add source if not present
                            push @deps, $source unless grep { $_ eq $source } @deps;
                            $rule = $suffix_rule{$suffix_key};
                            my $suffix_deps_ref = $suffix_deps{$suffix_key};
                            if ($suffix_deps_ref && @$suffix_deps_ref) {
                                my @suffix_deps_expanded = map {
                                    my $d = $_;
                                    $d =~ s/%/$stem/g;
                                    $d;
                                } @$suffix_deps_ref;
                                push @deps, @suffix_deps_expanded;
                            }
                            if ($source_can_build) {
                                warn "DEBUG: Using suffix rule $source_suffix$target_suffix for $target (source can be built from suffix rule)\n" if $ENV{SMAK_DEBUG};
                            } else {
                                warn "DEBUG: Using suffix rule $source_suffix$target_suffix for $target (with fixed deps)\n" if $ENV{SMAK_DEBUG};
                            }
                            last;
                        }
                    }
                }
            }

            # If still no rule found, try pattern rules
            # This ensures built-in pattern rules are only used as a fallback
            if (!$rule || $rule !~ /\S/) {
                # GNU make's implicit rule search; the explicit
                # prerequisites ought to exist
                if (my $m = implicit_search($target, [@deps])) {
                    $stem = $m->{stem};
                    my @rules = ref($pattern_rule{$m->{pkey}}) eq 'ARRAY' ? @{$pattern_rule{$m->{pkey}}} : ($pattern_rule{$m->{pkey}});
                    $rule = $rules[$m->{variant}] // '';
                    $matched_pkey = $m->{pkey};
                    $matched_pvariant = $m->{variant};
                    use Cwd 'getcwd';
                    my $cwd = getcwd();
                    # $< is the pattern's prerequisite: first
                    unshift @deps, map { resolve_vpath($_, $cwd) } @{$m->{deps}};
                    warn "DEBUG: implicit rule $m->{pkey} #$m->{variant} for $target (deps: @{$m->{deps}})\n" if $ENV{SMAK_DEBUG};
                }
            }
        }

        # For explicit rules, compute $* from target name if not already set by pattern/suffix rule
        if (!$stem && $target =~ /^(.+)\.([^.\/]+)$/) {
            $stem = $1;  # Target name without suffix (e.g., "main" from "main.o")
        }
    } elsif (exists $pattern_deps{$key}) {
        # Exact pattern match - check all variants and use the one whose source exists
        my $rules_ref = $pattern_rule{$key};
        my $deps_ref = $pattern_deps{$key};

        # Handle both old single-rule format and new array format
        my @rules = ref($rules_ref) eq 'ARRAY' ? @$rules_ref : ($rules_ref);
        my @deps_list = ref($deps_ref->[0]) eq 'ARRAY' ? @$deps_ref : ([$deps_ref]);

        # Try to find a variant whose source files exist
        my $best_variant = 0;  # Default to first variant

        for (my $i = 0; $i < @rules; $i++) {
            my @variant_deps = @{$deps_list[$i] || []};

            # Check if all prerequisites exist
            my $all_exist = 1;
            for my $dep (@variant_deps) {
                # Note: dependencies might have %, need to expand if this is a pattern
                my $dep_to_check = $dep;
                if ($dep =~ /%/ && $target =~ /^(.+)\.([^.]+)$/) {
                    # Extract stem from target and expand dependency
                    my $stem = $1;
                    $dep_to_check =~ s/%/$stem/g;
                }

                use Cwd 'getcwd';
                my $cwd = getcwd();
                my $dep_path = $dep_to_check =~ m{^/} ? $dep_to_check : "$cwd/$dep_to_check";

                unless (-e $dep_path) {
                    $all_exist = 0;
                    last;
                }
            }

            if ($all_exist && @variant_deps > 0) {
                $best_variant = $i;
                warn "DEBUG: Found existing source for variant $i of $target\n" if $ENV{SMAK_DEBUG};
                last;
            }
        }

        # Second pass: if no variant's prereqs exist, check which can be built
        if ($best_variant == 0) {
            for (my $i = 0; $i < @rules; $i++) {
                my @variant_deps = @{$deps_list[$i] || []};
                my $all_can_build = 1;
                for my $dep (@variant_deps) {
                    my $dep_to_check = $dep;
                    if ($dep =~ /%/ && $target =~ /^(.+)\.([^.]+)$/) {
                        my $stem = $1;
                        $dep_to_check =~ s/%/$stem/g;
                    }
                    use Cwd 'getcwd';
                    my $cwd = getcwd();
                    my $dep_path = $dep_to_check =~ m{^/} ? $dep_to_check : "$cwd/$dep_to_check";
                    unless (-e $dep_path || prereq_can_be_built($dep_to_check)) {
                        $all_can_build = 0;
                        last;
                    }
                }
                if ($all_can_build && @variant_deps > 0) {
                    $best_variant = $i;
                    warn "DEBUG: Found buildable source for variant $i of $target\n" if $ENV{SMAK_DEBUG};
                    last;
                }
            }
        }

        # Use best variant
        @deps = @{$deps_list[$best_variant] || []};
        $rule = $rules[$best_variant] || '';
        warn "DEBUG: Using variant $best_variant for exact pattern match $target\n" if $ENV{SMAK_DEBUG};
    } elsif (exists $pseudo_deps{$key}) {
        @deps = @{$pseudo_deps{$key} || []};
        $rule = $pseudo_rule{$key} || '';
    } else {
        # Try suffix rules FIRST (before pattern rules)
        # This ensures Makefile suffix rules take precedence over built-in pattern rules
        if ($target =~ /^(.+)(\.[^.\/]+)$/) {
            my $base = $1;
            my $target_suffix = $2;

            # Try each possible source suffix in order
            for my $source_suffix (@suffixes) {
                # Skip if this is the target suffix itself
                next if $source_suffix eq $target_suffix;

                # Check if a suffix rule exists for this source->target combination
                my $suffix_key = "$makefile\t$source_suffix\t$target_suffix";
                if (exists $suffix_rule{$suffix_key}) {
                    # Check if source file exists
                    my $source = "$base$source_suffix";
                    # Resolve source through vpath
                    use Cwd 'getcwd';
                    my $cwd = getcwd();
                    my $resolved_source = resolve_vpath($source, $cwd);

                    # The source may also be made by another suffix rule
                    # (tmux: cmd-parse.c from cmd-parse.y by .y.c; without
                    # this the built-in %.o: %.c compiled it without the
                    # makefile's .c.o flags)
                    if (-f $resolved_source || can_build_from_suffix_rule($source, $makefile)) {
                        # Found matching suffix rule and source file
                        $stem = $base;
                        $suffix_source = $source;
                        @deps = ($source);  # Store unresolved path, will be resolved later
                        $rule = $suffix_rule{$suffix_key};
                        my $suffix_deps_ref = $suffix_deps{$suffix_key};
                        if ($suffix_deps_ref && @$suffix_deps_ref) {
                            # Expand % in suffix rule dependencies (rare but possible)
                            my @suffix_deps_expanded = map {
                                my $d = $_;
                                $d =~ s/%/$stem/g;
                                $d;
                            } @$suffix_deps_ref;
                            push @deps, @suffix_deps_expanded;
                        }
                        warn "DEBUG: Using suffix rule $source_suffix$target_suffix for $target from $source\n" if $ENV{SMAK_DEBUG};
                        last;
                    }
                }
            }
        }

        # If still no rule found, try to find pattern rule match
        if (!$rule || $rule !~ /\S/) {
            if (my $m = implicit_search($target, [])) {
                $stem = $m->{stem};
                my @rules = ref($pattern_rule{$m->{pkey}}) eq 'ARRAY' ? @{$pattern_rule{$m->{pkey}}} : ($pattern_rule{$m->{pkey}});
                $rule = $rules[$m->{variant}] // '';
                $matched_pkey = $m->{pkey};
                $matched_pvariant = $m->{variant};
                use Cwd 'getcwd';
                my $cwd = getcwd();
                @deps = map { resolve_vpath($_, $cwd) } @{$m->{deps}};
                warn "DEBUG: implicit rule $m->{pkey} #$m->{variant} for $target (deps: @{$m->{deps}})\n" if $ENV{SMAK_DEBUG};
            }
        }

        # If still no rule found, try built-in implicit rules (like Make's built-in rules)
        if ((!$rule || $rule !~ /\S/) && !$switch{r}) {
            # Check for object file (.o) targets
            if ($target =~ /^(.+)\.o$/) {
                my $base = $1;
                # Try different source file extensions in order (C first, then C++)
                my @source_exts = ('c', 'cc', 'cpp', 'C', 'cxx', 'c++');
                for my $ext (@source_exts) {
                    next if $pattern_cancelled{"$makefile\t%.o\t%.$ext"};   # `%.o: %.c` with no recipe
                    my $source = "$base.$ext";
                    # Check if source file exists
                    if (-f $source) {
                        $stem = $base;
                        @deps = ($source);
                        # Use appropriate compilation rule based on extension
                        if ($ext eq 'c') {
                            $rule = "\t\$(COMPILE.c) \$(OUTPUT_OPTION) \$<\n";
                        } else {
                            $rule = "\t\$(COMPILE.cc) \$(OUTPUT_OPTION) \$<\n";
                        }
                        warn "DEBUG: Using built-in implicit rule for $target from $source\n" if $ENV{SMAK_DEBUG};
                        last;
                    }
                }
            }
        }
    }

    # Expand variables in dependencies (which are in $MV{VAR} format)
    # Note: Variables like $O can expand to multiple space-separated values
    @deps = map {
        my $dep = $_;
        # First convert $MV{VAR} back to $(VAR) format
        $dep = format_output($dep);
        # Then do full variable expansion (handles $(shell ...) and other functions)
        $dep = expand_vars($dep);
        # If expansion resulted in multiple space-separated values, split them
        if ($dep =~ /\s/) {
            split /\s+/, $dep;
        } else {
            $dep;
        }
    } @deps;
    # Flatten and filter empty strings
    @deps = grep { $_ ne '' } @deps;

    # Order-only prerequisites of the matched pattern rule (`%.o: | %/.`)
    if ($matched_pkey && ref($pattern_order_only{$matched_pkey}) eq 'ARRAY') {
        my $oo = $pattern_order_only{$matched_pkey};
        my @poo = @$oo && ref($oo->[0]) eq 'ARRAY' ? @{$oo->[$matched_pvariant] || []} : @$oo;
        push @order_only_prereqs, map { my $d = $_; $d =~ s/%/$stem/g; $d } @poo;
    }

    # Process order-only prerequisites the same way as normal dependencies
    @order_only_prereqs = map {
        my $dep = $_;
        # First convert $MV{VAR} back to $(VAR) format
        $dep = format_output($dep);
        # Then do full variable expansion (handles $(shell ...) and other functions)
        $dep = expand_vars($dep);
        # If expansion resulted in multiple space-separated values, split them
        if ($dep =~ /\s/) {
            split /\s+/, $dep;
        } else {
            $dep;
        }
    } @order_only_prereqs;
    @order_only_prereqs = grep { $_ ne '' } @order_only_prereqs;

    # Apply vpath resolution to all dependencies
    use Cwd 'getcwd';
    my $cwd = getcwd();
    @deps = map { resolve_vpath($_, $cwd) } @deps;
    @order_only_prereqs = map { resolve_vpath($_, $cwd) } @order_only_prereqs;

    # Filter out dependencies in ignored directories
    # Keep them separate for sanity checks and reporting
    my @ignored_deps;
    my @active_deps;
    for my $dep (@deps) {
        if (is_ignored_dir($dep)) {
            push @ignored_deps, $dep;
        } else {
            push @active_deps, $dep;
        }
    }
    @deps = @active_deps;

    # `all: ;` is stored as "\n", `all:` as ""
    $target_has_cmds{$target} = (($rule // '') ne '') ? 1 : 0;

    # Debug: show dependencies and rule status
    if ($ENV{SMAK_DEBUG}) {
        if (@deps) {
            warn "DEBUG[" . __LINE__ . "]:   Dependencies: " . join(', ', @deps) . "\n";
        }
        if (@ignored_deps && ($ENV{SMAK_DEBUG} || 0) >= 2) {
            warn "DEBUG[" . __LINE__ . "]:   Ignored dependencies (" . scalar(@ignored_deps) . "): " . join(', ', @ignored_deps[0..9]) . (@ignored_deps > 10 ? "... (" . (@ignored_deps - 10) . " more)" : "") . "\n";
        }
        if ($rule && $rule =~ /\S/) {
            warn "DEBUG[" . __LINE__ . "]:   Has rule: yes\n";
            my $rule_preview = substr($rule, 0, 100);
            $rule_preview =~ s/\n/\\n/g;
            warn "DEBUG[" . __LINE__ . "]:   Rule preview: '$rule_preview" . (length($rule) > 100 ? "...' (truncated)" : "'") . "\n";
        } else {
            warn "DEBUG[" . __LINE__ . "]:   Has rule: no\n";
        }
    }

    # Check if target is .PHONY
    # A target is phony if it appears as a dependency of .PHONY
    # Note: .PHONY is classified as a pseudo target (starts with .)
    my $is_phony = 0;
    my $phony_key = "$makefile\t.PHONY";
    if (exists $pseudo_deps{$phony_key}) {
        my @phony_targets = @{$pseudo_deps{$phony_key} || []};
        warn "DEBUG[" . __LINE__ . "]:   Found .PHONY with deps: " . join(', ', @phony_targets) . "\n" if $ENV{SMAK_DEBUG};
        # Expand variables in .PHONY dependencies
        @phony_targets = map {
            my $t = $_;
            while ($t =~ /\$MV\{([^}]+)\}/) {
                my $var = $1;
                my $val = $MV{$var} // '';
                $t =~ s/\$MV\{\Q$var\E\}/$val/;
            }
            $t;
        } @phony_targets;
        warn "DEBUG[" . __LINE__ . "]:   After expansion: " . join(', ', @phony_targets) . "\n" if $ENV{SMAK_DEBUG};
        $is_phony = 1 if grep { $_ eq $target } @phony_targets;
    } else {
        warn "DEBUG[" . __LINE__ . "]:   No .PHONY target found in pseudo_deps\n" if $ENV{SMAK_DEBUG};
    }

    # Auto-detect common phony target names even without .PHONY declaration
    # This is a pragmatic extension to standard Make behavior
    if (!$is_phony && is_conventional_phony($target)) {
        warn "DEBUG[" . __LINE__ . "]:   Auto-detecting '$target' as phony (common target name)\n" if $ENV{SMAK_DEBUG};
        $is_phony = 1;
    }

    warn "DEBUG[" . __LINE__ . "]:   is_phony=$is_phony\n" if $ENV{SMAK_DEBUG};

    # make: a prerequisite that is no target, matches no rule and is not a
    # file (here or through VPATH) cannot be made
    # (.DEFAULT's recipe makes it, if there is one)
    if (!$is_phony && !$matched_key && !$matched_pkey && $suffix_source eq ''
        && ($rule // '') eq '' && !@deps && !@order_only_prereqs
        && !exists $pseudo_deps{$key} && !$relay_capture_mode
        && !-e $target && !-e resolve_vpath($target, '.')) {
        if (defined(my $def = default_recipe())) {
            $rule = $def;
        } elsif ($depth > 0) {
            die "$MKP: *** No rule to make target '$target'"
                . (defined $needed_by ? ", needed by '$needed_by'" : '')
                . ($keep_going ? ".\n" : ".  Stop.\n");
        }
    }

    # Warn if phony target exists as a file
    # (GNU make says nothing here; lua ships a script named `all`.)
    if ($is_phony && -e $target && ($ENV{SMAK_DEBUG} || ($ENV{SMAK_VERBOSE} // '') eq '1')) {
        warn "$MKP: Warning: phony target '$target' exists as a file and will be ignored\n";
    }

    # If not .PHONY and target is up-to-date, handle based on rebuild_missing_intermediates setting
    # In relay_capture_mode, skip this check — capture everything and let the parent decide
    unless ($is_phony || $relay_capture_mode) {
        warn "DEBUG[" . __LINE__ . "]:   Checking if target exists and is up-to-date...\n" if $ENV{SMAK_DEBUG};
        # GNU make: a target with deps but no recipe is never out-of-date —
        # the dep line is just for ordering, not rebuilding.  If it exists
        # on disk, treat it as up-to-date regardless of dep timestamps.
        my $no_recipe = !defined $rule || $rule !~ /\S/;
        if (-e $target && ($no_recipe || !needs_rebuild($target))) {
            warn "DEBUG:   Target '$target' is up-to-date, skipping\n" if $ENV{SMAK_DEBUG};

            # Check for missing intermediate dependencies
            if ($rebuild_missing_intermediates) {
                # Default behavior (match make): rebuild missing intermediates even if target is up-to-date
                for my $dep (@deps) {
                    next if $dep =~ /^\.PHONY$/;
                    next if $dep !~ /\S/;

                    # Check if dependency file exists (relative to current working directory)
                    if (!-e $dep) {
                        # A dep present via VPATH is NOT missing. In an out-of-tree
                        # build (e.g. Verilator configured from a separate build dir),
                        # `configure`/`configure.ac` live in $(srcdir) and are found
                        # by make through `vpath %`/VPATH. Without this check smak
                        # thought `configure` was a missing intermediate and ran
                        # `autoconf` in the build dir ("autoconf: error: no input
                        # file"), aborting the build. Match make: resolve via vpath
                        # first and skip if it exists there.
                        my $vp = resolve_vpath($dep, '.');
                        next if $vp ne $dep && -e $vp;

                        # Check if dependency has a rule (is an intermediate, not a source file)
                        my $dep_key = "$makefile\t$dep";
                        my $has_rule = exists $fixed_rule{$dep_key} || exists $pattern_rule{$dep_key};

                        if ($has_rule) {
                            warn "$MKP: Rebuilding missing intermediate '$dep' (even though '$target' is up-to-date)\n";
                            build_target($dep, $visited, $depth + 1);
                        }
                    }
                }
            } else {
                # Optimized behavior: notify about missing intermediates but don't rebuild
                for my $dep (@deps) {
                    next if $dep =~ /^\.PHONY$/;
                    next if $dep !~ /\S/;

                    if (!-e $dep) {
                        my $dep_key = "$makefile\t$dep";
                        my $has_rule = exists $fixed_rule{$dep_key} || exists $pattern_rule{$dep_key};

                        if ($has_rule) {
                            warn "$MKP: Note: intermediate '$dep' is missing but not rebuilt (target '$target' up-to-date, sources unchanged)\n";
                        }
                    }
                }
            }

            # Remove from stale cache if it was there
            delete $stale_targets_cache{$target};
            return;
        }
        warn "DEBUG[" . __LINE__ . "]:   Target needs rebuilding\n" if $ENV{SMAK_DEBUG};
        # Track this target as stale (needs rebuilding)
        $stale_targets_cache{$target} = time();
    }

    # Apply target-specific variables in ephemeral context.
    # GNU make propagates these to the target's rule and all prerequisites.
    my $tsv_saved = apply_target_specific_vars($target);

    # Recursively build order-only prerequisites first (they must exist before normal prerequisites)
    # Order-only prerequisites don't affect timestamp checking, but must be built before the target
    unless ($job_server_socket) {
        if (@order_only_prereqs) {
            warn "DEBUG[" . __LINE__ . "]:   Building " . scalar(@order_only_prereqs) . " order-only prerequisites...\n" if $ENV{SMAK_DEBUG};
            for my $prereq (@order_only_prereqs) {
                warn "DEBUG[" . __LINE__ . "]:     Building order-only prerequisite: $prereq\n" if $ENV{SMAK_DEBUG};
                local $needed_by = $target;
                build_target($prereq, $visited, $depth + 1);
            }
        }
    }

    # Recursively build dependencies
    # In parallel mode (non-dry-run), skip this - let job-master handle dependency expansion
    # In dry-run mode, always expand locally to print all commands
    warn "DEBUG[" . __LINE__ . "]:   Checking job_server_socket: " . (defined $job_server_socket ? "SET (fd=" . fileno($job_server_socket) . ")" : "NOT SET") . "\n" if $ENV{SMAK_DEBUG};
    if (!$job_server_socket || $dry_run_mode) {
        warn "DEBUG[" . __LINE__ . "]:   Building " . scalar(@deps) . " dependencies" . ($dry_run_mode ? " (dry-run mode)" : " sequentially (no job server)") . "...\n" if $ENV{SMAK_DEBUG};
        # In dry-run mode, temporarily disable job server for recursive builds
        # This ensures commands are printed locally, not submitted to job-server
        local $job_server_socket = $dry_run_mode ? undef : $job_server_socket;
        my $dep_failed = 0;
        for my $dep (@deps) {
            warn "DEBUG[" . __LINE__ . "]:     Building dependency: $dep\n" if $ENV{SMAK_DEBUG};
            local $active_pattern_chain{$matched_pkey} = 1 if $matched_pkey;
            local $needed_by = $target;
            if ($keep_going && !$job_server_socket) {
                # -k: report the failure and go on with the other prerequisites
                $dep_failed = 1 unless keep_going_build($dep, $visited, $depth + 1);
            } else {
                build_target($dep, $visited, $depth + 1);
            }
        }
        if ($dep_failed) {
            restore_target_specific_vars($tsv_saved);
            $kg_failed{$target} = 1;
            STDOUT->flush();
            print STDERR "$MKP: Target '$target' not remade because of errors.\n"
                if $depth == 0 && !$dry_run_mode && !switch_on('q');
            die $NOT_REMADE;
        }
        warn "DEBUG[" . __LINE__ . "]:   Finished building dependencies\n" if $ENV{SMAK_DEBUG};

        # make decides after remaking the prerequisites, by their times: the
        # up-front check above assumed a prerequisite that "needs rebuild"
        # changes, but lz4's `liblz4.so.1: liblz4.so.1.10.0` (a phony that
        # re-links a symlink) leaves the file it points to untouched, so
        # liblz4.so was not remade by make and must not be here.
        if (!$job_server_socket && !$dry_run_mode && !$relay_capture_mode && !$is_phony
            && defined $rule && $rule =~ /\S/ && -e $target) {
            require Time::HiRes;
            my $t_mtime = (Time::HiRes::stat($target))[9];
            my $phony_key = "$makefile\t.PHONY";
            my %declared_phony = map { $_ => 1 } @{$pseudo_deps{$phony_key} || []};
            my $stale = 0;
            for my $dep (@deps) {
                next if $dep =~ /^\.PHONY$/ || $dep !~ /\S/;
                my $d_mtime = (Time::HiRes::stat($dep))[9];
                if ($declared_phony{$dep} || !defined $d_mtime || exists $Smak::dirty_files{$dep}
                    || $d_mtime > $t_mtime) {
                    $stale = 1;
                    last;
                }
            }
            if (!$stale) {
                warn "DEBUG:   Target '$target' is up-to-date after building its prerequisites\n" if $ENV{SMAK_DEBUG};
                delete $stale_targets_cache{$target};
                restore_target_specific_vars($tsv_saved);
                return;
            }
        }
    } else {
        warn "DEBUG[" . __LINE__ . "]:   Skipping dependency expansion - job server will handle it\n" if $ENV{SMAK_DEBUG};
    }

    warn "DEBUG[" . __LINE__ . "]:   Checking if should execute rule: rule defined=" . (defined $rule ? "yes" : "no") . ", has content=" . (($rule && $rule =~ /\S/) ? "yes" : "no") . "\n" if $ENV{SMAK_DEBUG};
    if ($ENV{SMAK_DEBUG} && defined $rule) {
        my $rule_preview = substr($rule, 0, 100);
        $rule_preview =~ s/\n/\\n/g;
        warn "DEBUG[" . __LINE__ . "]:   Rule value: '$rule_preview" . (length($rule) > 100 ? "...' (truncated)" : "'") . "\n";
    }

    warn "DEBUG[" . __LINE__ . "]:   rule='$rule' (". (defined $rule ? "defined" : "undef") . ", " . ($rule ? "truthy" : "falsy") . "), deps=" . scalar(@deps) . ", job_server=" . (defined $job_server_socket ? "yes" : "no") . "\n" if $ENV{SMAK_DEBUG};

    # Capture target info for btree if capture mode is active
    if ($capture_targets) {
        use Cwd 'getcwd';
        my $cwd = getcwd();
        # Look up multi-output siblings from matched pattern rule
        my @siblings;
        if ($matched_pkey && $stem ne '') {
            my ($mf_part, $pattern_part) = split(/\t/, $matched_pkey, 2);
            my $target_key = "$makefile\t$pattern_part";
            warn "DEBUG SIBLING LOOKUP: target='$target' matched_pkey='$matched_pkey' stem='$stem' target_key='$target_key' exists=" . (exists $multi_output_siblings{$target_key} ? "YES" : "NO") . " keys=" . join(",", keys %multi_output_siblings) . "\n" if $ENV{SMAK_DEBUG};
            if (exists $multi_output_siblings{$target_key}) {
                @siblings = map { my $s = $_; $s =~ s/%/$stem/g; $s } @{$multi_output_siblings{$target_key}};
            }
        } else {
            warn "DEBUG SIBLING LOOKUP: target='$target' matched_pkey=" . ($matched_pkey // 'undef') . " stem='$stem' - skipped\n" if $ENV{SMAK_DEBUG} && $target =~ /parse/;
        }
        $capture_targets->{$target} = {
            deps => [@deps],
            order_only => [@order_only_prereqs],
            rule => $rule || '',
            exec_dir => $cwd,
            siblings => [@siblings],
        };
    }

    # Grouped targets: the group's recipe runs once, for the first of them
    if ($rule && $rule =~ /\S/ && (my $g = $grouped_siblings{"$makefile\t$target"})) {
        if ($grouped_done{"$makefile\t$target"}) {
            $rule = '';
        } else {
            $grouped_done{"$makefile\t$_"} = 1 for @$g;
        }
    }

    # Execute rule if it exists (submit_job is blocking, so no need to wait)
    if ($rule && $rule =~ /\S/) {
        warn "DEBUG[" . __LINE__ . "]:   Executing rule for target '$target'\n" if $ENV{SMAK_DEBUG};
        # An intermediate file made here is deleted at the end (the
        # job-master does this for -j builds)
        push @intermediates_made, [$target, $target]
            if $depth > 0 && !$job_server_socket && !$dry_run_mode && !-e $target
               && is_intermediate_candidate($target);
        # Convert $MV{VAR} to $(VAR) for expansion
        my $converted = format_output($rule);
        warn "DEBUG[" . __LINE__ . "]:   After format_output\n" if $ENV{SMAK_DEBUG};

        # Compute source prerequisite ($<) before variable expansion
        # so automatic variables are available for functions like $(notdir $@)
        my $source_prereq = $deps[0] || '';
        if ($suffix_source) {
            $source_prereq = $suffix_source;
            warn "DEBUG[" . __LINE__ . "]:   Using suffix_source='$suffix_source' for \$<\n" if $ENV{SMAK_DEBUG};
        } elsif ($stem && @deps > 0) {
            for my $dep (@deps) {
                next if $dep =~ /dirstamp$/;
                next if $dep =~ /\.deps\//;
                $source_prereq = $dep;
                last;
            }
        }

        # Resolve source prerequisite through VPATH if $< appears in the recipe
        # (leading ./ dropped from the name first, as GNU make does)
        $source_prereq =~ s{^(?:\./)+(?=.)}{} unless $vpath_found{$source_prereq};
        my $resolved_source_prereq = $source_prereq;
        if ($converted =~ /\$</ && $source_prereq) {
            use Cwd 'getcwd';
            my $cwd = getcwd();
            $resolved_source_prereq = resolve_vpath($source_prereq, $cwd);
            warn "DEBUG[" . __LINE__ . "]:   source_prereq='$source_prereq', resolved='$resolved_source_prereq'\n" if $ENV{SMAK_DEBUG};
        }

        # Set automatic variable context so expand_vars can resolve $@, $<, etc.
        # inside function arguments (e.g., $(notdir $@) in recursively-expanded vars)
        local %auto_vars = (
            '@' => $target,
            '<' => $resolved_source_prereq,
            # $^ without duplicates, $+ with them (redis: `ar rcs $@ $+`)
            '^' => join(' ', do { my %s; grep { !$s{$_}++ } @deps }),
            '+' => join(' ', @deps),
            '|' => join(' ', do { my %s; grep { !$s{$_}++ } @order_only_prereqs }),
            '?' => join(' ', newer_prereqs($target, \@deps, '.')),
            '*' => $stem // '',
        );

        # Expand variables (auto vars are resolved inside expand_vars), each
        # recipe line with its place in the makefile ($recipe_loc: $(error)
        # in it, and "[FILE:LINE: target] Error N"); make expands all of a
        # recipe's lines before it runs the first
        my $locs = ($matched_key && defined $fixed_rule{$matched_key} && $fixed_rule{$matched_key} eq $rule)
            ? $rule_locs{$matched_key} : $recipe_locs_by_text{$rule};
        my (@exp_parts, @line_locs);
        {
            my @src = split /\n/, $converted, -1;
            pop @src if @src && $src[-1] eq '' && $converted =~ /\n\z/;
            for my $i (0 .. $#src) {
                local $recipe_loc = $locs ? $locs->[$i] : undef;
                my $e = expand_vars($src[$i]);
                push @exp_parts, $e;
                push @line_locs, $recipe_loc;   # one per source line
            }
        }
        my $expanded = join("\n", @exp_parts) . ($converted =~ /\n\z/ ? "\n" : '');
        # A multi-line expansion (git's `define version_gen` body) splits into
        # recipe lines only at unescaped newlines: backslash-newline continues
        # the shell command, as in make
        $expanded =~ s/\\\n/\x00BSNL\x00/g;
        warn "DEBUG[" . __LINE__ . "]:   After expand_vars\n" if $ENV{SMAK_DEBUG};

        # Detect automake-style suffix rule patterns
        my $is_automake_suffix = ($expanded =~ /depbase=`[^`]+`.*?\$depbase\.Tpo.*?\$depbase\.Po/);

        # Update capture with fully expanded command (for job server dispatch)
        if ($capture_targets && exists $capture_targets->{$target}) {
            $capture_targets->{$target}{expanded_rule} = $expanded;
            # exported variables with the target's values (recipe_env), for
            # the job a relay submits
            $capture_targets->{$target}{env} = recipe_env();
        }

        warn "DEBUG[" . __LINE__ . "]:   About to execute commands\n" if $ENV{SMAK_DEBUG};

        # If this is an automake suffix rule, preprocess it
        # Skip in --no-builtins mode (e.g., -n dry-run) to keep commands matching make -n output
        if ($is_automake_suffix && !$no_builtins) {
            warn "DEBUG[" . __LINE__ . "]:   Detected automake suffix rule, preprocessing...\n" if $ENV{SMAK_DEBUG};
            $expanded = preprocess_automake_suffix_rule($expanded, $target);
            warn "DEBUG[" . __LINE__ . "]:   After preprocessing:\n$expanded\n" if $ENV{SMAK_DEBUG};
        }

        local $silent_mode = 1 if is_silent_target($target);
        note_recipe_start($target);

        # Under -j the job-master runs the target's whole recipe from its own
        # copy of the rules, so if any line has to go there, send the target
        # once and run nothing here (a builtin line run here as well printed
        # twice: `$(if ..,@echo a,@echo b)` + `@echo done` in zstd).
        if ($job_server_socket && 0 != $jobs) {
            my $needs_server = @deps > 0;
            for my $l (split /\n/, $expanded) {
                next unless $l =~ /\S/;
                my ($t) = strip_command_prefixes($l);
                $needs_server = 1 unless is_builtin_command($t);
            }
            if ($needs_server) {
                use Cwd 'getcwd';
                $commands_started++;
                submit_job($target, $expanded, getcwd());
                $expanded = '';
            }
        }

        # Exported variables with the target's values (recipe_env)
        my $renv = recipe_env() || {};
        local @ENV{keys %$renv} = values %$renv;
        delete $ENV{$_} for grep { !defined $renv->{$_} } keys %$renv;

        # Execute each command line
        my @run_locs = map { my $e = $exp_parts[$_]; ($line_locs[$_]) x scalar(my @l = split /\n/, ($e =~ s/\\\n/\x00BSNL\x00/gr), -1) } 0 .. $#exp_parts;
        my $line_idx = -1;
        for my $cmd_line (split /\n/, $expanded) {
            $line_idx++;
            local $recipe_loc = $run_locs[$line_idx];
            my $echoed_line = 0;  # a sub-make line is echoed before it runs
            warn "DEBUG[" . __LINE__ . "]:     Processing command line\n" if $ENV{SMAK_DEBUG};
            next unless $cmd_line =~ /\S/;  # Skip empty lines
            $commands_started++;

            warn "DEBUG[" . __LINE__ . "]:     Command: $cmd_line\n" if $ENV{SMAK_DEBUG};

            # Strip command prefixes @ (silent) and - (ignore errors) for display/flags
            # Extract leading whitespace first
            my $leading_space = '';
            my $cmd_for_parsing = $cmd_line;
            if ($cmd_for_parsing =~ /^(\s+)/) {
                $leading_space = $1;
                $cmd_for_parsing =~ s/^\s+//;
            }
            my ($clean_cmd, $silent, $ignore_errors) = strip_command_prefixes($cmd_for_parsing);
            my $display_cmd = unescape_dollars($clean_cmd);   # $$ is shown as $; make drops leading blanks
            if ($clean_cmd !~ /\S/) { $commands_started--; next }   # a line of just `@` / `-`: nothing runs

            # Handle built-in mv commands (works in both dry-run and normal mode)
            # In dry-run mode, builtin_mv skips actual work but marks as done
            if ($clean_cmd =~ /^mv\s+(.+)$/) {
                my $mv_args = $1;
                warn "DEBUG[" . __LINE__ . "]:     Detected built-in mv command\n" if $ENV{SMAK_DEBUG};

                # Parse mv arguments: -f source dest
                if ($mv_args =~ /^-f\s+(\S+)\s+(\S+)/) {
                    my ($source, $dest) = ($1, $2);

                    # Print command unless silent
                    unless ($silent_mode || $silent) {
                        print "mv -f $source $dest\n";
                    }
                    builtin_mv($source, $dest);
                    next;
                }
            }

            # Translate "make" to "smak" for built-in handling
            # This allows smak to handle recursive $(MAKE) invocations
            # Use word boundary to avoid matching inside cmake, automake, etc.
            my $normalized_cmd = $clean_cmd;
            # Only the command word (at the start, or after && or ;): a value
            # such as P=/p/review-make-x on the line is passed as it is
            $normalized_cmd =~ s{(^|&&\s*|;\s*)((?:[\w/.-]*/)?)make(?=\s|$)}{$1$2smak}g;

            # Normalize "cd DIR && make/smak TARGET" to "make/smak -C DIR TARGET" for built-in handling
            if ($normalized_cmd =~ /cd\s+(\S+)\s+&&\s+(.*?(?:make|smak).*)$/) {
                my ($dir, $make_cmd) = ($1, $2);
                # Remove quotes from directory if present
                $dir =~ s/^['"]//;
                $dir =~ s/['"]$//;

                # Check if make_cmd already has -C option
                unless ($make_cmd =~ /\s-C\s/) {
                    # Add -C DIR to the make command
                    if ($make_cmd =~ /^(\S+)(\s+.*)$/) {
                        $normalized_cmd = "$1 -C $dir$2";
                    } elsif ($make_cmd =~ /^(\S+)$/) {
                        $normalized_cmd = "$1 -C $dir";
                    }
                    warn "DEBUG[" . __LINE__ . "]: Normalized 'cd && make' to: $normalized_cmd\n" if $ENV{SMAK_DEBUG};
                }
            }

            # Handle compound commands with multiple commands chained with &&
            # This MUST come before the simple rm check below, otherwise compound commands
            # starting with rm will be caught by the simple rm handler
            # Split and execute each as a built-in (rm, make/smak, etc.)
            # NOTE: Handle in-process when:
            # - There's NO job server (sequential mode), OR
            # - In dry-run mode (need to expand all commands for printing)
            # Otherwise let the job-server handle compound commands (parallel mode)
            if (($dry_run_mode || !$job_server_socket) && $clean_cmd =~ /&&/) {
                warn "DEBUG[" . __LINE__ . "]: Found compound command: $clean_cmd\n" if $ENV{SMAK_DEBUG};
                # Split on && and check if we can handle all parts as built-ins
                my @parts = split(/\s+&&\s+/, $clean_cmd);
                my $can_handle_all = 1;
                for my $part (@parts) {
                    my $check_part = $part;
                    # Unwrap (cmd || true) pattern
                    if ($check_part =~ /^\s*\((.+?)\s*\|\|\s*true\s*\)\s*$/) {
                        $check_part = $1;
                    }
                    # Unwrap (cmd) pattern
                    elsif ($check_part =~ /^\s*\((.+)\)\s*$/) {
                        $check_part = $1;
                    }
                    # Allow 'true' or 'false' as terminating commands
                    next if $check_part =~ /^\s*(true|false)\s*$/;
                    # Check if it's a built-in we can handle (rm, cd, make/smak)
                    # Note: 'cd' is handled specially - it's just skipped in execution since
                    # the directory change is incorporated into the -C option of make/smak
                    unless ($check_part =~ /^\s*(?:rm|cd)\b/ || $check_part =~ /\b(make|smak)\s/ || $check_part =~ m{/smak(?:\s|$)}) {
                        warn "DEBUG[" . __LINE__ . "]: Cannot handle part: $part\n" if $ENV{SMAK_DEBUG};
                        $can_handle_all = 0;
                        last;
                    }
                }

                if ($can_handle_all) {
                    warn "DEBUG[" . __LINE__ . "]: Splitting compound command with built-ins\n" if $ENV{SMAK_DEBUG};

                    # Print the original command first (like make -n does)
                    # In dry-run mode, always print even if @ prefix was used (like make -n)
                    unless ($silent_mode || (!$dry_run_mode && $silent)) {
                        print "$display_cmd\n";
                        $echoed_line = 1;   # a later path taking over must not print it again
                    }

                    # Execute each part as a builtin; if any part can't be handled,
                    # hand it and the remainder to the external command path
                    my $all_handled = 1;
                    for my $i (0 .. $#parts) {
                        my $exec_part = $parts[$i];
                        # Unwrap (cmd || true) pattern
                        if ($exec_part =~ /^\s*\((.+?)\s*\|\|\s*true\s*\)\s*$/) {
                            $exec_part = $1;
                        }
                        # Unwrap (cmd) pattern
                        elsif ($exec_part =~ /^\s*\((.+)\)\s*$/) {
                            $exec_part = $1;
                        }

                        # Skip cd commands - directory change is handled via -C option
                        # by normalize_cd_make() earlier in the pipeline
                        next if $exec_part =~ /^\s*cd\s/;
                        # Skip true/false
                        next if $exec_part =~ /^\s*(true|false)\s*$/;

                        my $exit = execute_builtin($exec_part);
                        if (!defined $exit) {
                            # Not a builtin - hand remainder to external execution
                            warn "DEBUG[" . __LINE__ . "]: Part not builtin: $exec_part\n" if $ENV{SMAK_DEBUG};
                            $all_handled = 0;
                            last;
                        }
                        if ($exit != 0) {
                            die "$MKP: *** [" . err_target($target) . "] Error $exit\n" . delete_on_error($target) unless $ignore_errors;
                            last;  # && semantics: stop on failure
                        }
                    }
                    next if $all_handled;
                }
            }

            # Handle rm commands as built-ins (both normal and dry-run mode)
            # This avoids job server overhead for simple file removal commands
            # This must come AFTER compound command handling above
            # Skip commands with && - those are handled by the && sequence logic
            if ($clean_cmd =~ /^rm\s+(.+)$/ && $clean_cmd !~ /\s(?:&&|;)\s/) {
                my $rm_args = $1;
                warn "DEBUG[" . __LINE__ . "]:     Detected built-in rm command\n" if $ENV{SMAK_DEBUG};

                # Parse rm arguments
                my @args = split(/\s+/, $rm_args);

                # Print command before execution
                # In dry-run mode, print even if @ prefix was used (like make -n)
                unless ($silent_mode || (!$dry_run_mode && $silent)) {
                    print "$display_cmd\n";
                }

                # Execute the built-in rm
                my $result = builtin_rm(@args);
                if (!$result && !$ignore_errors) {
                    die "$MKP: *** [" . err_target($target) . "] Error 1\n" . delete_on_error($target);
                }
                next;
            }

            # Check if this is a recursive make/smak invocation (both dry-run and normal mode)
            # Match: make/smak at start, or path ending in /make or /smak, followed by space or end
            # A sequential build runs it as a sub-make, as make does (its own
            # MAKELEVEL, MAKEFLAGS, smak[N]: messages, "Entering directory");
            # -n and the job-master expand it here.
            if (($dry_run_mode || $job_server_socket)
                && $normalized_cmd =~ /^(?:[\w\/.-]*\/)?(?:make|smak)(?:\.pl)?(?:\s|$)/) {
                warn "DEBUG[" . __LINE__ . "]: Detected recursive make/smak: $normalized_cmd\n" if $ENV{SMAK_DEBUG};

                # Parse the make/smak command line to extract -f, -C directory, variables, and targets
                my ($sub_makefile, $sub_directory, $sub_vars_ref, @sub_targets) = parse_make_command($normalized_cmd);

                warn "DEBUG[" . __LINE__ . "]: Parsed makefile='$sub_makefile' directory='$sub_directory' targets=(" . join(',', @sub_targets) . ")\n" if $ENV{SMAK_DEBUG};

                # If parse returned nothing useful (e.g., compound command like "smak -C a && smak -C b"),
                # fall through to external command execution - let the shell handle it
                if (!$sub_makefile && !$sub_directory && !@sub_targets) {
                    warn "DEBUG[" . __LINE__ . "]: Parse returned nothing - falling through to external execution\n" if $ENV{SMAK_DEBUG};
                    goto EXECUTE_EXTERNAL_COMMAND;
                }

                # Handle -C directory option via execute_builtin (fork-and-expand)
                if ($sub_directory) {
                    # Relay capture mode: don't expand recursive makes - they run
                    # as the captured target's command (after its prerequisites:
                    # redis's `module_tests: redis-server ; $(MAKE) -C ../tests/modules`),
                    # spawning their own relays. Expanding them here as well
                    # submitted the sub-make's jobs with no ordering, twice.
                    if ($relay_capture_mode) {
                        warn "DEBUG[" . __LINE__ . "]: Relay capture mode - skipping fork-expand of recursive make\n" if $ENV{SMAK_DEBUG};
                        goto EXECUTE_EXTERNAL_COMMAND;
                    }
                    # Echoed like any recipe line (make prints `make -C sub`)
                    my $echo = !$silent_mode && ($dry_run_mode || !$silent)
                        && !(($job_server_socket || $in_job_server) && !$dry_run_mode);
                    if ($echo && !$echoed_line) { print "$display_cmd\n"; STDOUT->flush(); $echoed_line = 1; }
                    my $exit = execute_builtin($normalized_cmd);
                    if (!defined $exit) {
                        # Not handled (parallel mode or other) - fall through to external execution
                        goto EXECUTE_EXTERNAL_COMMAND;
                    }
                    # A failed sub-make fails this target, as in make
                    if ($exit != 0 && !$ignore_errors) {
                        die "$MKP: *** [" . err_target($target) . "] Error $exit\n" . delete_on_error($target);
                    }


                    # Check for backticks in variable values
                    # In dry-run mode: expand backticks via shell, then continue internal expansion
                    # In sequential mode without job server: fall back to external execution
                    if ($sub_vars_ref && %$sub_vars_ref) {
                        my $has_backticks = 0;
                        for my $var (keys %$sub_vars_ref) {
                            if ($sub_vars_ref->{$var} =~ /`/) {
                                $has_backticks = 1;
                                last;
                            }
                        }
                        if ($has_backticks) {
                            if ($dry_run_mode) {
                                # Dry-run mode: expand backticks via shell so we can show expanded commands
                                warn "DEBUG[" . __LINE__ . "]: Dry-run mode - expanding backticks via shell\n" if $ENV{SMAK_DEBUG};
                                for my $var (keys %$sub_vars_ref) {
                                    if ($sub_vars_ref->{$var} =~ /`/) {
                                        my $val = $sub_vars_ref->{$var};
                                        # Use shell to expand backticks
                                        my $expanded = `echo "$val"`;
                                        chomp $expanded if defined $expanded;
                                        $sub_vars_ref->{$var} = $expanded // $val;
                                        warn "DEBUG[" . __LINE__ . "]: Expanded $var: '$val' -> '$expanded'\n" if $ENV{SMAK_DEBUG};
                                    }
                                }
                            } else {
                                # Sequential mode: fall back to external execution
                                warn "DEBUG[" . __LINE__ . "]: Variable contains backticks, falling back to external execution\n" if $ENV{SMAK_DEBUG};
                                goto EXECUTE_EXTERNAL_COMMAND;
                            }
                        }
                    }
                    next;
                }

                if ($sub_makefile) {
                    # In parallel mode, let the job server handle -f recursive
                    # makes via builtin fork + child relay for parallelism.
                    # Fork-and-wait is only used in sequential mode (no job server).
                    if ($job_server_socket && !$dry_run_mode) {
                        goto EXECUTE_EXTERNAL_COMMAND;
                    }

                    # Check if any variable values contain backticks that need shell evaluation
                    # If so, fall back to external execution so the shell can handle them
                    if ($sub_vars_ref && %$sub_vars_ref) {
                        for my $var (keys %$sub_vars_ref) {
                            if ($sub_vars_ref->{$var} =~ /`/) {
                                warn "DEBUG[" . __LINE__ . "]: Variable $var contains backticks, falling back to external execution\n" if $ENV{SMAK_DEBUG};
                                goto EXECUTE_EXTERNAL_COMMAND;
                            }
                        }
                    }

                    # Determine the makefile name (use default if not specified)
                    $sub_makefile = default_makefile() unless $sub_makefile;

                    unless ($silent_mode || $silent || $echoed_line) {
                        print "$display_cmd\n";
                    }

                    # Fork a child to handle the sub-makefile.
                    # The child parses, builds, and exits — no save/restore needed.
                    STDOUT->flush();
                    my $pid = fork();
                    if (!defined $pid) {
                        warn "Cannot fork for sub-makefile '$sub_makefile': $!\n";
                        goto EXECUTE_EXTERNAL_COMMAND;
                    }
                    if ($pid == 0) {
                        # Child: disposable process for sub-makefile
                        # Don't use parent's job server socket — parent is
                        # blocked in waitpid and can't read completions
                        $job_server_socket = undef;
                        $makefile = $sub_makefile;
                        # Apply command-line variable overrides BEFORE parsing
                        # so $(VAR) references in targets/rules expand correctly
                        if ($sub_vars_ref && %$sub_vars_ref) {
                            for my $var (keys %$sub_vars_ref) {
                                set_cmd_var($var, $sub_vars_ref->{$var});
                            }
                        }
                        set_cmd_goals(@sub_targets);
                        eval { parse_makefile($makefile); };
                        if ($@) {
                            warn "Warning: Could not parse sub-makefile '$makefile': $@\n";
                            exit(2);
                        }
                        if (@sub_targets) {
                            for my $sub_target (@sub_targets) {
                                build_target($sub_target, {}, 0);
                            }
                        } else {
                            my $first_target = get_first_target($makefile);
                            build_target($first_target, {}, 0) if $first_target;
                        }
                        exit(0);
                    }
                    # Parent: wait for child to finish
                    waitpid($pid, 0);
                    if ($? != 0 && !$dry_run_mode) {
                        my $exit_code = $? >> 8;
                        die "$MKP: *** Sub-makefile '$sub_makefile' failed (exit $exit_code)\n";
                    }
                    next;
                } else {
                    # No -f or -C options, build targets in current makefile.
                    # Not with command-line variables: the makefile must be
                    # read again with them (zstd: `$(MAKE) $@ BUILD_DIR=obj/..`
                    # selects the `else` side of `ifndef BUILD_DIR`).
                    if ($sub_vars_ref && %$sub_vars_ref) {
                        goto EXECUTE_EXTERNAL_COMMAND;
                    }
                    # Relay capture mode: as for `$(MAKE) -C dir` above.  The
                    # target is submitted with this line as its command, and
                    # the sub-make it starts submits its own jobs; expanded
                    # here as well, the same targets were submitted by two
                    # relays, the first of which was never told they were done.
                    if ($relay_capture_mode) {
                        goto EXECUTE_EXTERNAL_COMMAND;
                    }
                    # Before recursing into sub-targets, build the parent's dependencies
                    # This handles cases like: all: gitsha.h config.h; $(MAKE) all-am
                    # where gitsha.h and config.h must be built before all-am
                    if (@deps && $job_server_socket) {
                        warn "DEBUG[" . __LINE__ . "]:   Building " . scalar(@deps) . " parent deps before same-dir recursive make\n" if $ENV{SMAK_DEBUG};
                        for my $dep (@deps) {
                            warn "DEBUG[" . __LINE__ . "]:     Building parent dep: $dep\n" if $ENV{SMAK_DEBUG};
                            build_target($dep, $visited, $depth + 1);
                        }
                    }

                    # Print command before execution
                    unless ($silent_mode || $silent || $echoed_line) {
                        print "$display_cmd\n";
                    }

                    if (@sub_targets) {
                        for my $sub_target (@sub_targets) {
                            build_target($sub_target, $visited, $depth + 1);
                        }
                    } else {
                        # No targets specified, build first target
                        my $first_target = get_first_target($makefile);
                        build_target($first_target, $visited, $depth + 1) if $first_target;
                    }

                    next;
                }
            }

            EXECUTE_EXTERNAL_COMMAND:
            # Execute command - use job system if available, otherwise sequential
            # Built-in commands (rm, mv, recursive smak -C) can be handled in-process,
            # BUT only if the target has no dependencies. Targets with dependencies
            # must go through the job server for proper dependency tracking.
            use Cwd 'getcwd';
            my $cwd = getcwd();
            my $use_builtin = is_builtin_command($cmd_line);
            # Compound recursive make chains (e.g., "smak -C dir1 && smak -C dir2 && true")
            # must go to the job server for parallel execution, even if they're "builtins"
            my $compound_recursive = ($use_builtin && $cmd_line =~ /&&/ &&
                $cmd_line =~ /(?:make|smak)(?:\.pl)?\s.*-C/);
            # Submit to job server if: job server exists AND jobs > 0 AND
            # (command is not built-in OR target has dependencies that need tracking
            #  OR it's a compound recursive make chain that benefits from parallel forking)
            if ($job_server_socket && 0 != $jobs && (!$use_builtin || @deps > 0 || $compound_recursive)) {
                warn "DEBUG[" . __LINE__ . "]:     Using job server ($jobs)\n" if $ENV{SMAK_DEBUG};
                # Parallel mode - submit to job server (job master will echo the command)
                submit_job($target, $cmd_line, $cwd);
            } else {
                warn "DEBUG[" . __LINE__ . "]:     Sequential execution (job_server_socket=" . (defined $job_server_socket ? "defined" : "undef") . ", jobs=$jobs, dry_run=$dry_run_mode, builtin=$use_builtin)\n" if $ENV{SMAK_DEBUG};
                # Sequential mode or built-in command - echo command here, then execute directly
                # In dry-run mode without job server, we must print here since there's no dummy worker
                # In dry-run mode, always print (like make -n) - ignore @ prefix
                unless ($silent_mode || (!$dry_run_mode && $silent) || $echoed_line) {
                    print "$display_cmd\n";
                }
                execute_command_sequential($target, $cmd_line, $cwd);
                warn "DEBUG[" . __LINE__ . "]:     Command completed\n" if $ENV{SMAK_DEBUG};
            }
        }
    } elsif ($job_server_socket && @deps > 0 && !$dry_run_mode) {
        # In parallel mode with no rule but has dependencies
        # Submit to job-master for dependency expansion
        # (Skip in dry-run mode - we already printed all commands recursively)
        use Cwd 'getcwd';
        my $cwd = getcwd();
        warn "DEBUG: Submitting composite target '$target' to job-master\n" if $ENV{SMAK_DEBUG};
        # The job-master remakes the prerequisites; whether it will run
        # anything ("Nothing to be done" otherwise) is judged here
        my %seen;
        $commands_started++ if grep { will_run_commands($_, \%seen) } @deps;
        submit_job($target, "true", $cwd);
    }

    # Restore %MV after target-specific variable context
    restore_target_specific_vars($tsv_saved);
}

# collect_target_graph: Walk cached rule tables to collect all targets and their
# dependencies/rules starting from a root target. Used by btree and job server.
# Returns: (\%all_targets, \%target_info)
#   all_targets: target => [deps]
#   target_info: target => { rule, exec_dir, siblings, compound_parent }
sub collect_target_graph {
    my ($root_target) = @_;
    my %all_targets;
    my %target_info;
    my %visited;

    my $walk;
    $walk = sub {
        my ($tgt, $depth) = @_;
        $depth //= 0;
        return if $visited{$tgt}++ || $depth > 100;

        my $key = "$makefile\t$tgt";
        my @deps;
        my $rule = '';
        my $stem = $static_stem{$key} // '';
        my @siblings;

        # Check fixed rules first
        if (exists $fixed_deps{$key}) {
            @deps = @{$fixed_deps{$key} || []};
            $rule = $fixed_rule{$key} || '';
        }

        # Try pattern rules if no fixed rule
        if (!$rule || $rule !~ /\S/) {
            for my $match (find_matching_patterns($tgt)) {
                my ($pkey, $match_stem) = @$match;
                {
                        $stem = $match_stem;
                        my $deps_ref = $pattern_deps{$pkey} || [];
                        my $rule_ref = $pattern_rule{$pkey} || '';

                        # Get deps (expand stem)
                        my @pdeps = (ref($deps_ref) eq 'ARRAY' && ref($deps_ref->[0]) eq 'ARRAY') ?
                                    @{$deps_ref->[0]} : (ref($deps_ref) eq 'ARRAY' ? @$deps_ref : ());
                        @pdeps = map { my $d = $_; $d =~ s/%/$stem/g; $d } @pdeps;
                        push @deps, @pdeps;

                        $rule = ref($rule_ref) eq 'ARRAY' ? $rule_ref->[0] : $rule_ref;
                        $rule =~ s/\$\*/$stem/g if $stem;

                        # Check for multi-output siblings
                        my ($mf_part, $pattern_part) = split(/\t/, $pkey, 2);
                        my $target_key = "$makefile\t$pattern_part";
                        if (exists $multi_output_siblings{$target_key}) {
                            @siblings = map { my $s = $_; $s =~ s/%/$stem/g; $s } @{$multi_output_siblings{$target_key}};
                        }
                        last;
                }
            }
        }

        # Check pseudo rules
        if (!$rule && exists $pseudo_deps{$key}) {
            @deps = @{$pseudo_deps{$key} || []};
            $rule = $pseudo_rule{$key} || '';
        }

        # Add order-only deps
        if (exists $fixed_order_only{$key}) {
            push @deps, @{$fixed_order_only{$key} || []};
        }

        # Expand variables in deps (same as build_target: format_output + expand_vars)
        @deps = map {
            my $d = $_;
            $d = format_output($d);
            $d = expand_vars($d);
            if ($d =~ /\s/) { split /\s+/, $d; } else { $d; }
        } @deps;
        @deps = grep { defined $_ && $_ ne '' && /\S/ && !/dirstamp$/ && !/\.deps\// && !m{^/usr/} } @deps;

        # Determine exec_dir from target path
        my $exec_dir = '.';
        if ($tgt =~ m{^(.+)/[^/]+$}) {
            $exec_dir = $1;
        }

        # Store target info
        $all_targets{$tgt} = \@deps;
        $target_info{$tgt} = {
            rule => $rule,
            exec_dir => $exec_dir,
            siblings => \@siblings,
            compound_parent => '',
        };

        # Handle compound targets
        if (@siblings > 1) {
            my $compound = join('&', sort @siblings);
            $all_targets{$compound} = \@deps;
            (my $siblings_str = $compound) =~ s/&/ /g;
            $target_info{$compound} = {
                rule => $rule,
                exec_dir => $exec_dir,
                siblings => \@siblings,
                compound_parent => '',
                post_build => "check-siblings $siblings_str",
            };
            for my $sib (@siblings) {
                $target_info{$sib} = {
                    rule => "(built by $compound)",
                    exec_dir => $exec_dir,
                    siblings => [],
                    compound_parent => $compound,
                };
                $all_targets{$sib} = [$compound];
            }
        }

        # Recurse into dependencies
        for my $dep (@deps) {
            $walk->($dep, $depth + 1);
        }
    };

    $walk->($root_target, 0);
    return (\%all_targets, \%target_info);
}

# Run check mode: compare smak -n output with make -n
# Returns: (match_status, report_text)
#   match_status: 1 = match, 0 = differ, -1 = error
#
# Note: This is a simple comparison tool. Both smak and make dry-run outputs
# should already be fully expanded/normalized by their respective engines.
# Differences found here indicate bugs in smak's dry-run expansion logic.
# Run the built-in worker protocol test suite.
# Accepts a connected worker socket and exercises the full EXTERNAL_CMDS protocol.
# Returns ($pass_count, $fail_count).
sub run_test_worker {
    my ($worker) = @_;
    my ($pass, $fail) = (0, 0);
    my $task_id = 0;

    # Helper: read lines from worker until READY, collecting them
    my $read_until_ready = sub {
        my @lines;
        while (1) {
            my $line = <$worker>;
            return (undef, @lines) unless defined $line;
            chomp $line;
            push @lines, $line;
            last if $line eq 'READY';
        }
        return (1, @lines);
    };

    # Helper: send a task and collect response
    my $send_task = sub {
        my (%opts) = @_;
        $task_id++;
        my $dir = $opts{dir} // '/tmp';
        my @cmds = @{$opts{cmds} // ['true']};
        my @builtins = @{$opts{builtins} // []};
        my $dry = $opts{dry} ? '_DRY' : '';

        print $worker "TASK $task_id\n";
        print $worker "DIR $dir\n";
        print $worker "EXTERNAL_CMDS$dry " . scalar(@cmds) . "\n";
        print $worker "$_\n" for @cmds;
        print $worker "TRAILING_BUILTINS " . scalar(@builtins) . "\n";
        print $worker "$_\n" for @builtins;
        $worker->flush();

        return $read_until_ready->();
    };

    my $report = sub {
        my ($ok, $name, $reason) = @_;
        if ($ok) {
            print "  PASS: $name\n";
            $pass++;
        } else {
            print "  FAIL: $name - $reason\n";
            $fail++;
        }
    };

    print "Worker Protocol Test Suite\n";
    print "=" x 40 . "\n";

    # --- Test 1: READY handshake ---
    {
        my $line = <$worker>;
        chomp $line if defined $line;
        $report->(defined $line && $line eq 'READY',
                  'READY handshake',
                  "expected READY, got: " . ($line // 'EOF'));
    }

    # --- Test 2: ENV exchange ---
    {
        print $worker "ENV_START\n";
        print $worker "ENV SMAK_TEST_VAR=hello_from_test\n";
        print $worker "ENV_END\n";
        $worker->flush();
        # Worker silently absorbs ENV - no response expected.
        # We verify it worked by using the variable in a later test.
        $report->(1, 'ENV exchange', '');
    }

    # --- Test 3: Simple task (true) ---
    {
        my ($ok, @lines) = $send_task->(cmds => ['true']);
        my $has_start = grep { /^TASK_START $task_id$/ } @lines;
        my $has_end = grep { /^TASK_END $task_id 0$/ } @lines;
        my $has_ready = grep { $_ eq 'READY' } @lines;
        $report->($ok && $has_start && $has_end && $has_ready,
                  'Simple task (true)',
                  "responses: " . join(', ', @lines));
    }

    # --- Test 4: Output capture (echo) ---
    {
        my ($ok, @lines) = $send_task->(cmds => ['echo hello_world']);
        my @outputs = grep { /^OUTPUT / } @lines;
        my $has_hello = grep { /hello_world/ } @outputs;
        my $has_end = grep { /^TASK_END $task_id 0$/ } @lines;
        $report->($ok && $has_hello && $has_end,
                  'Output capture (echo)',
                  "outputs: " . join(', ', @outputs));
    }

    # --- Test 5: Multi-command task ---
    {
        my ($ok, @lines) = $send_task->(cmds => ['echo first', 'echo second']);
        my @outputs = map { /^OUTPUT (.*)/ ? $1 : () } @lines;
        my $has_first = grep { /first/ } @outputs;
        my $has_second = grep { /second/ } @outputs;
        $report->($ok && $has_first && $has_second,
                  'Multi-command task',
                  "outputs: " . join(', ', @outputs));
    }

    # --- Test 6: Trailing builtins ---
    {
        my $test_dir = "/tmp/smak-test-worker-$$";
        # First ensure clean state
        system("rm -rf $test_dir");
        my ($ok, @lines) = $send_task->(
            cmds => ['true'],
            builtins => ["mkdir -p $test_dir"],
        );
        my $dir_exists = -d $test_dir;
        system("rm -rf $test_dir");
        my $has_end = grep { /^TASK_END $task_id 0$/ } @lines;
        $report->($ok && $dir_exists && $has_end,
                  'Trailing builtins (mkdir)',
                  "dir_exists=$dir_exists, responses: " . join(', ', @lines));
    }

    # --- Test 7: Failure handling ---
    {
        my ($ok, @lines) = $send_task->(cmds => ['false']);
        my ($end_line) = grep { /^TASK_END $task_id / } @lines;
        my $exit_nonzero = 0;
        if ($end_line && $end_line =~ /^TASK_END \d+ (\d+)$/) {
            $exit_nonzero = ($1 != 0);
        }
        $report->($ok && $exit_nonzero,
                  'Failure handling (false)',
                  "end_line: " . ($end_line // 'none'));
    }

    # --- Test 8: Directory handling ---
    {
        my ($ok, @lines) = $send_task->(dir => '/tmp', cmds => ['pwd']);
        my @outputs = map { /^OUTPUT (.*)/ ? $1 : () } @lines;
        # pwd may resolve symlinks, so check for /tmp or /private/tmp
        my $in_tmp = grep { m{/tmp} } @outputs;
        $report->($ok && $in_tmp,
                  'Directory handling (pwd in /tmp)',
                  "outputs: " . join(', ', @outputs));
    }

    # --- Test 9: ENV variable propagation ---
    {
        my ($ok, @lines) = $send_task->(cmds => ['sh -c "echo $SMAK_TEST_VAR"']);
        my @outputs = map { /^OUTPUT (.*)/ ? $1 : () } @lines;
        my $has_val = grep { /hello_from_test/ } @outputs;
        $report->($ok && $has_val,
                  'ENV variable propagation',
                  "outputs: " . join(', ', @outputs));
    }

    # --- Test 10: SHUTDOWN ---
    {
        print $worker "SHUTDOWN\n";
        $worker->flush();
        # Worker should disconnect cleanly
        my $line = <$worker>;
        # EOF (undef) or no more data = clean shutdown
        $report->(!defined $line,
                  'SHUTDOWN (clean disconnect)',
                  "got: " . ($line // 'EOF (correct)'));
    }

    print "=" x 40 . "\n";
    print "$pass passed, $fail failed\n";
    return ($pass, $fail);
}

sub run_check_mode {
    my ($target, $makefile_path) = @_;

    my @report;
    push @report, "=== smak -check: Comparing dry-run output ===";
    push @report, "Target: $target";
    push @report, "Makefile: $makefile_path";
    push @report, "";

    # Step 1: Run smak -n externally (uses same code path as normal builds)
    # This ensures we test the actual smak behavior, not a special code path
    use FindBin qw($RealBin);
    my $smak_cmd = "$RealBin/smak -n --no-builtins -f " . quotemeta($makefile_path) . " " . quotemeta($target) . " 2>&1";
    my $smak_output = `$smak_cmd`;
    my $smak_exit = $? >> 8;

    if ($smak_exit != 0 && $smak_output =~ /No rule to make target/) {
        return (-1, "Error: smak -n failed:\n$smak_output");
    }
    my @smak_commands = normalize_check_output($smak_output, 'smak');

    # Step 2: Run make -n -k and capture output
    # Fork and exec make with a cleaned environment:
    # - Remove smak directory from PATH (smak script puts it first)
    # - Clear MAKE-related variables so make uses its own defaults
    # - Use -k (keep-going) so make produces maximum output even if some
    #   targets fail (e.g., missing version.exe in iverilog vvp)
    my $make_output;
    my $make_exit;
    my $pid = open(my $make_fh, '-|');
    if (!defined $pid) {
        return (-1, "Error: Could not fork for make -n: $!");
    }
    if ($pid == 0) {
        # Child: clean up environment and exec make
        # Remove smak directory from PATH
        my @path_dirs = split(/:/, $ENV{PATH} || '');
        @path_dirs = grep { $_ !~ m{/smak(?:/|$)} } @path_dirs;
        $ENV{PATH} = join(':', @path_dirs);
        # Clear make-related variables
        delete $ENV{MAKE};
        delete $ENV{MAKEFLAGS};
        delete $ENV{MAKELEVEL};
        # Redirect stderr to stdout
        open(STDERR, '>&', STDOUT);
        exec('make', '-n', '-k', '-f', $makefile_path, $target);
        die "exec make failed: $!";
    }
    # Parent: read output
    {
        local $/;
        $make_output = <$make_fh>;
    }
    close($make_fh);
    $make_exit = $? >> 8;

    my @make_commands = normalize_check_output($make_output, 'make');

    # Debug: show what we're comparing
    if ($ENV{SMAK_CHECK_DEBUG}) {
        warn "DEBUG: make -n -f $makefile_path $target\n";
        warn "DEBUG: raw make output (first 3 lines):\n";
        my @raw_make = split(/\n/, $make_output);
        warn "  $_\n" for @raw_make[0..2];
        warn "DEBUG: smak commands (" . scalar(@smak_commands) . "):\n";
        warn "  $_\n" for @smak_commands[0..9];
        warn "DEBUG: make commands (" . scalar(@make_commands) . "):\n";
        warn "  $_\n" for @make_commands[0..9];
    }

    # Step 3: Compare command sets
    # Only "make_only" commands are errors (smak is missing something).
    # "smak_only" commands are informational - smak may handle targets
    # that make -n can't reach (e.g., make errors on missing generated files).
    my %smak_set = map { $_ => 1 } @smak_commands;
    my %make_set = map { $_ => 1 } @make_commands;

    my @smak_only = grep { !exists $make_set{$_} } @smak_commands;
    my @make_only = grep { !exists $smak_set{$_} } @make_commands;

    my $common = scalar(@make_commands) - scalar(@make_only);

    # Step 4: Generate report
    if (@make_only) {
        push @report, "ERRORS - commands in make -n but not in smak:";
        push @report, "  - $_" for @make_only;
        push @report, "";
    }

    if (@smak_only) {
        push @report, "Info: " . scalar(@smak_only) . " extra command(s) in smak (not in make -n)";
        if ($ENV{SMAK_CHECK_DEBUG} || @smak_only <= 10) {
            push @report, "  + $_" for @smak_only;
        } else {
            push @report, "  + $_" for @smak_only[0..4];
            push @report, "  ... and " . (@smak_only - 5) . " more (set SMAK_CHECK_DEBUG=1 to see all)";
        }
        push @report, "";
    }

    if (@make_only == 0) {
        push @report, "Result: MATCH - $common common command(s)";
        push @report, "  (smak also produces " . scalar(@smak_only) . " additional command(s))" if @smak_only;
    } else {
        push @report, "Result: MISMATCH - " . scalar(@make_only) . " command(s) missing from smak";
        push @report, "  common: $common, smak extra: " . scalar(@smak_only) . ", make extra: " . scalar(@make_only);
    }

    my $match = (@make_only == 0) ? 1 : 0;
    return ($match, join("\n", @report) . "\n");
}

# -test mode: full regression test
# Runs: check, sequential build+verify, -j1 build+verify, -j3 build+verify
# Returns exit code (0=pass, 1=fail)
sub run_test_mode {
    my ($target1, $target2, $makefile_path) = @_;

    use FindBin qw($RealBin);
    use File::Basename qw(dirname basename);
    my $smak = "$RealBin/smak";
    my $mf = quotemeta($makefile_path);
    my $t1 = quotemeta($target1);
    my $t2 = quotemeta($target2);
    # Derive working directory from makefile path so relative paths work
    my $mf_dir = dirname($makefile_path);
    my $cd = ($mf_dir ne '.' && $mf_dir ne '') ? "-C " . quotemeta($mf_dir) : '';
    my $pass_count = 0;
    my $fail_count = 0;
    my $step = 0;

    my $run = sub {
        my ($desc, $cmd) = @_;
        $step++;
        print "--- Step $step: $desc ---\n";
        print "  \$ $cmd\n";
        my $rc = system($cmd);
        $rc = $rc >> 8 if $rc > 0;
        if ($rc != 0) {
            print "  FAIL (exit $rc)\n\n";
            $fail_count++;
            return 0;
        }
        print "  ok\n\n";
        $pass_count++;
        return 1;
    };

    # Verify make <target2> has nothing to do (all targets are up-to-date)
    # Uses make -q which exits 0 if up-to-date, 1 if needs work, 2 if error
    my $verify_up_to_date = sub {
        my ($desc) = @_;
        $step++;
        print "--- Step $step: $desc ---\n";

        # Fork to clean environment (remove smak from PATH, clear MAKE vars)
        my $pid = open(my $fh, '-|');
        if (!defined $pid) {
            print "  FAIL - fork failed: $!\n\n";
            $fail_count++;
            return 0;
        }
        if ($pid == 0) {
            my @path_dirs = split(/:/, $ENV{PATH} || '');
            @path_dirs = grep { $_ !~ m{/smak(?:/|$)} } @path_dirs;
            $ENV{PATH} = join(':', @path_dirs);
            delete $ENV{MAKE};
            delete $ENV{MAKEFLAGS};
            delete $ENV{MAKELEVEL};
            open(STDERR, '>&', STDOUT);
            my @make_args = ('make', '-q');
            push @make_args, '-C', $mf_dir if $mf_dir ne '.' && $mf_dir ne '';
            push @make_args, '-f', $makefile_path, $target2;
            exec(@make_args);
            die "exec make failed: $!";
        }
        my $output;
        { local $/; $output = <$fh>; }
        close($fh);
        my $rc = $? >> 8;

        print "  \$ make -q -C $mf_dir -f $makefile_path $target2\n";
        if ($rc == 0) {
            print "  ok (make confirms up-to-date)\n\n";
            $pass_count++;
            return 1;
        } else {
            print "  FAIL - make -q exit $rc (targets need rebuilding)\n";
            # Show what make -n would do for diagnostic purposes
            if ($pid == 0 || 1) {
                my $pid2 = open(my $fh2, '-|');
                if (defined $pid2 && $pid2 == 0) {
                    my @path_dirs = split(/:/, $ENV{PATH} || '');
                    @path_dirs = grep { $_ !~ m{/smak(?:/|$)} } @path_dirs;
                    $ENV{PATH} = join(':', @path_dirs);
                    delete $ENV{MAKE};
                    delete $ENV{MAKEFLAGS};
                    delete $ENV{MAKELEVEL};
                    open(STDERR, '>&', STDOUT);
                    my @make_args = ('make', '-n');
                    push @make_args, '-C', $mf_dir if $mf_dir ne '.' && $mf_dir ne '';
                    push @make_args, '-f', $makefile_path, $target2;
                    exec(@make_args);
                    die "exec make failed: $!";
                }
                if (defined $pid2) {
                    my $diag;
                    { local $/; $diag = <$fh2>; }
                    close($fh2);
                    my @lines = grep { /\S/ }
                                grep { !/^make\[\d+\]: (Entering|Leaving) directory/ }
                                grep { !/^make\[\d+\]: Nothing to be done/ }
                                grep { !/^make: Nothing to be done/ }
                                grep { !/^make\[\d+\]: '.*' is up to date/ }
                                split(/\n/, $diag);
                    if (@lines) {
                        print "  make -n shows:\n";
                        for my $line (@lines[0..($#lines > 9 ? 9 : $#lines)]) {
                            print "    $line\n";
                        }
                        print "    ... (" . scalar(@lines) . " total)\n" if @lines > 10;
                    }
                }
            }
            print "\n";
            $fail_count++;
            return 0;
        }
    };

    print "=== smak -test=$target1,$target2 ===\n";
    print "Makefile: $makefile_path\n\n";

    # Clear smak cache to ensure fresh parsing
    my $cache_dir = get_cache_dir();
    my $clear_cache = sub {
        if ($cache_dir && -d $cache_dir) {
            use File::Path qw(remove_tree);
            remove_tree($cache_dir, { safe => 1 });
            print "  (cleared cache: $cache_dir)\n";
        }
    };

    # Phase 1: -check (dry-run comparison)
    print "=== Phase 1: -check ===\n\n";
    $clear_cache->();
    $run->("smak $target1 (setup)", "$smak $cd -f $mf $t1 2>&1") or goto DONE;
    $run->("-check", "$smak $cd -f $mf -check 2>&1") or goto DONE;

    # Phase 2: sequential build + verify
    print "=== Phase 2: sequential build ===\n\n";
    $clear_cache->();
    $run->("smak $target1 (clean)", "$smak $cd -f $mf $t1 2>&1") or goto DONE;
    $run->("smak $target2 (sequential)", "$smak $cd -f $mf $t2 2>&1") or goto DONE;
    $verify_up_to_date->("verify make $target2 is up-to-date") or goto DONE;

    # Phase 3: -j1 build + verify
    print "=== Phase 3: -j1 build ===\n\n";
    $clear_cache->();
    $run->("smak $target1 (clean)", "$smak $cd -f $mf $t1 2>&1") or goto DONE;
    $run->("smak -j1 $target2", "$smak $cd -f $mf -j1 $t2 2>&1") or goto DONE;
    $verify_up_to_date->("verify make $target2 is up-to-date (-j1)") or goto DONE;

    # Phase 4: -j3 build + verify
    print "=== Phase 4: -j3 build ===\n\n";
    $clear_cache->();
    $run->("smak $target1 (clean)", "$smak $cd -f $mf $t1 2>&1") or goto DONE;
    $run->("smak -j3 $target2", "$smak $cd -f $mf -j3 $t2 2>&1") or goto DONE;
    $verify_up_to_date->("verify make $target2 is up-to-date (-j3)") or goto DONE;

    DONE:
    my $total = $pass_count + $fail_count;
    print "=== Results: $pass_count/$total passed";
    if ($fail_count > 0) {
        print ", $fail_count FAILED";
    }
    print " ===\n";
    return $fail_count > 0 ? 1 : 0;
}

# Normalize dry-run output for comparison
# Only does minimal formatting normalization - the actual command content
# should match between smak and make if smak's expansion is correct.
sub normalize_check_output {
    my ($output, $source) = @_;

    my @raw_lines = split(/\n/, $output);
    my @lines;

    # First pass: join continuation lines (ending with \)
    my $continued = '';
    for my $line (@raw_lines) {
        if ($line =~ s/\s*\\$//) {
            $continued .= $line . ' ';
        } else {
            if ($continued) {
                push @lines, $continued . $line;
                $continued = '';
            } else {
                push @lines, $line;
            }
        }
    }
    push @lines, $continued if $continued;

    my @commands;
    for my $line (@lines) {
        # Skip empty lines
        next if $line =~ /^\s*$/;

        # Skip smak-specific headers (not actual commands)
        next if $source eq 'smak' && $line =~ /^\s*Building:/;
        next if $source eq 'smak' && $line =~ /^\s*Dependencies:/;
        next if $source eq 'smak' && $line =~ /^\s*\(up-to-date\)/;

        # Skip make status messages (not actual commands)
        next if $line =~ /^make\[\d+\]: (Entering|Leaving) directory/;
        next if $line =~ /^make\[\d+\]: Nothing to be done/;
        next if $line =~ /^make: Nothing to be done/;

        # Skip make error/warning messages (from -k keep-going mode)
        next if $line =~ /^make(?:\[\d+\])?: \*\*\*/;
        next if $line =~ /^make(?:\[\d+\])?: Target '.*' not remade/;
        next if $line =~ /^make(?:\[\d+\])?: Failed to remake makefile/;

        # Skip automake config header boilerplate (test -f config.h || ...)
        next if $line =~ /^\s*test\s+-f\s+\S+\.h\s+\|\|/;

        # Normalize whitespace
        $line =~ s/^\s+//;
        $line =~ s/\s+$//;
        $line =~ s/\s+/ /g;

        # Strip automake silent-rules echo prefix (e.g., echo "  CC      " target;)
        # make -n shows these but smak doesn't expand $(AM_V_CC) the same way
        $line =~ s/^echo\s+"[^"]*"\s+\S+\s*;\s*//;

        # Normalize shell command substitutions $(...) — make -n prints these
        # literally while smak pre-evaluates them (with different results)
        # Use a recursive approach that handles nested parens and escaped parens
        my $changed = 1;
        while ($changed) {
            $changed = 0;
            # Match $( ... ) allowing nested parens by counting depth
            if ($line =~ /\$\(/) {
                my $pos = $-[0];
                my $depth = 0;
                my $i = $pos + 1;  # skip the $
                for (; $i < length($line); $i++) {
                    my $c = substr($line, $i, 1);
                    if ($c eq '(') { $depth++; }
                    elsif ($c eq ')') {
                        $depth--;
                        if ($depth == 0) {
                            # Found matching close paren - remove $(...) block
                            substr($line, $pos, $i - $pos + 1, '');
                            $changed = 1;
                            last;
                        }
                    }
                }
            }
        }

        # Re-normalize whitespace after $(...) stripping (may leave double spaces)
        $line =~ s/\s+/ /g;
        $line =~ s/^\s+//;
        $line =~ s/\s+$//;

        # Normalize ./ prefixes (make is inconsistent about these)
        $line =~ s{(\s)\.\/}{$1}g;   # " ./" -> " "
        $line =~ s{^\.\/}{};          # Leading "./" -> ""

        # Normalize smak paths to "make" for comparison
        # Handles: /path/to/smak, /path/to/smak.pl, ./smak, smak.pl -> make
        $line =~ s{(?:^|(?<=\s)|(?<=&&\s)|(?<=;\s))(?:[\w/.+-]*[/])?smak(?:\.pl)?(?=\s|$)}{make}g;

        push @commands, $line if $line =~ /\S/;
    }

    return @commands;
}

sub add_rule {
    my ($target, $deps, $rule_text) = @_;

    my $type = classify_target($target);
    my $key = "$makefile\t$target";

    # Transform $(VAR) and $X to $MV{VAR} and $MV{X}
    $rule_text = transform_make_vars($rule_text);
    $deps = transform_make_vars($deps);

    my @deps_array = split /\s+/, $deps;

    if ($type eq 'fixed') {
        $fixed_rule{$key} = $rule_text . "\n";
        $fixed_deps{$key} = \@deps_array;
    } elsif ($type eq 'pattern') {
        $pattern_rule{$key} = $rule_text . "\n";
        $pattern_deps{$key} = \@deps_array;
    } elsif ($type eq 'pseudo') {
        $pseudo_rule{$key} = $rule_text . "\n";
        $pseudo_deps{$key} = \@deps_array;
    }

    # Track modification
    my $escaped_rule = $rule_text;
    $escaped_rule =~ s/\n/\\n/g;
    $escaped_rule =~ s/\t/\\t/g;
    push @modifications, "add-rule $target : $deps : $escaped_rule\n";

    print "Added rule for '$target'\n";
}

sub modify_rule {
    my ($target, $rule_text) = @_;

    my $type = classify_target($target);
    my $key = "$makefile\t$target";

    # Transform $(VAR) and $X to $MV{VAR} and $MV{X}
    $rule_text = transform_make_vars($rule_text);

    my $found = 0;
    if ($type eq 'fixed' && exists $fixed_rule{$key}) {
        $fixed_rule{$key} = $rule_text . "\n";
        $found = 1;
    } elsif ($type eq 'pattern' && exists $pattern_rule{$key}) {
        $pattern_rule{$key} = $rule_text . "\n";
        $found = 1;
    } elsif ($type eq 'pseudo' && exists $pseudo_rule{$key}) {
        $pseudo_rule{$key} = $rule_text . "\n";
        $found = 1;
    }

    if ($found) {
        # Track modification
        my $escaped_rule = $rule_text;
        $escaped_rule =~ s/\n/\\n/g;
        $escaped_rule =~ s/\t/\\t/g;
        push @modifications, "mod-rule $target : $escaped_rule\n";
        print "Modified rule for '$target'\n";
    } else {
        print "Rule '$target' not found\n";
    }
}

sub modify_deps {
    my ($target, $deps) = @_;

    my $type = classify_target($target);
    my $key = "$makefile\t$target";

    # Transform $(VAR) and $X to $MV{VAR} and $MV{X}
    $deps = transform_make_vars($deps);

    my @deps_array = split /\s+/, $deps;

    my $found = 0;
    if ($type eq 'fixed' && exists $fixed_deps{$key}) {
        $fixed_deps{$key} = \@deps_array;
        $found = 1;
    } elsif ($type eq 'pattern' && exists $pattern_deps{$key}) {
        $pattern_deps{$key} = \@deps_array;
        $found = 1;
    } elsif ($type eq 'pseudo' && exists $pseudo_deps{$key}) {
        $pseudo_deps{$key} = \@deps_array;
        $found = 1;
    }

    if ($found) {
        # Track modification
        push @modifications, "mod-deps $target : $deps\n";
        print "Modified dependencies for '$target'\n";
    } else {
        print "Target '$target' not found\n";
    }
}

sub delete_rule {
    my ($target) = @_;

    my $type = classify_target($target);
    my $key = "$makefile\t$target";

    my $found = 0;
    if ($type eq 'fixed') {
        delete $fixed_rule{$key} if exists $fixed_rule{$key};
        delete $fixed_deps{$key} if exists $fixed_deps{$key};
        $found = 1;
    } elsif ($type eq 'pattern') {
        delete $pattern_rule{$key} if exists $pattern_rule{$key};
        delete $pattern_deps{$key} if exists $pattern_deps{$key};
        $found = 1;
    } elsif ($type eq 'pseudo') {
        delete $pseudo_rule{$key} if exists $pseudo_rule{$key};
        delete $pseudo_deps{$key} if exists $pseudo_deps{$key};
        $found = 1;
    }

    if ($found) {
        # Track modification
        push @modifications, "del-rule $target\n";
        print "Deleted rule '$target'\n";
    } else {
        print "Rule '$target' not found\n";
    }
}

sub save_modifications {
    my ($output_file) = @_;

    open(my $out_fh, '>', $output_file) or die "Cannot open '$output_file' for writing: $!\n";

    for my $mod (@modifications) {
        print $out_fh $mod;
    }

    close($out_fh);
    print "Saved modifications to '$output_file'\n";
}

our $interactive = 0;
our $busy = 0; # more to do, not just waiting.
our $rp_pending = 0;

# Unified CLI - handles both standalone and attached modes
sub unified_cli {
    my %opts = @_;
    # Options:
    #   socket         => Job server socket (if attached)
    #   server_pid     => Job server PID (if we own it)
    #   mode           => 'standalone' | 'attached'
    #   jobs           => Number of parallel jobs
    #   makefile       => Makefile path
    #   own_server     => 1 if we started the server, 0 if attaching
    #   prompt         => CLI prompt string (optional)
    #   term           => Term::ReadLine object (optional)

    use IO::Select;
    use lib '.';

    my $mode = $opts{mode} || 'standalone';
    my $socket = $opts{socket};
    my $server_pid = $opts{server_pid};
    my $own_server = $opts{own_server} // ($mode eq 'standalone' ? 1 : 0);
    my $jobs = $opts{jobs} || 1;
    my $makefile = $opts{makefile} || 'Makefile';
    my $quiet = $opts{opts} || 1;

    my $prompt = $opts{prompt} || 'smak> ';
    my $ret = "detach";

    # Track state
    my $watch_enabled = 0;
    my $exit_requested = 0;
    my $detached = 0;
    my $watcher_pid;        # Auto-rescan watcher process ID
    my $watcher_socket;     # Socket for communication with watcher

    if (! $quiet) {
	print "Smak CLI - type 'help' for commands\n";
	print "Mode: $mode\n";
	print "Makefile: $makefile\n";
	print "Parallel jobs: $jobs\n" if $jobs > 1;
	print "\n";
    }

    # Claim CLI ownership
    $SmakCli::cli_owner = $$;
    $ENV{SMAK_CLI_PID} = $SmakCli::cli_owner;
    $ENV{SMAK_PID}     = $$;

    # Broadcast ownership to job server and all workers via SIGWINCH
    if ($socket && $server_pid) {
        # Send ownership info to job server
        print $socket "CLI_OWNER $$\n";
        $socket->flush() if $socket->can('flush');

        # Signal all processes to pick up the new CLI owner
        kill 'WINCH', $server_pid if $server_pid > 0;

        # Auto-enable watch mode if FUSE is detected
        if ($ENV{SMAK_FUSE_DETECTED}) {
            print $socket "WATCH_START\n";
            $socket->flush();
            my $response = <$socket>;
            if ($response) {
                chomp $response;
                if ($response eq 'WATCH_STARTED') {
                    $watch_enabled = 1;
                    print "Watch mode enabled (FUSE file change notifications active)\n";
                } elsif ($response =~ /^WATCH_UNAVAILABLE/) {
                    print STDERR "Warning: FUSE detected but watch mode unavailable\n" if $ENV{SMAK_DEBUG};
                }
            }
        }
    }

    # Helper: check for asynchronous notifications and job output
    my %recent_file_notifications;  # Track recent file notifications to avoid spam
    my $check_notifications = sub {
        # Handle cancel request from signal handler
        if ($SmakCli::cancel_requested) {
	    warn "DEBUG: cancel requested ($SmakCli::cancel_requested)\n" if $ENV{SMAK_DEBUG};
            if (defined $socket) {
                eval {
                    print $socket "KILL_WORKERS\n";
                    $socket->flush();
                    # Drain any pending responses
                    my $sel = IO::Select->new($socket);
                    while ($sel->can_read(0.3)) {
                        my $drain = <$socket>;
                        last unless defined $drain;
                        warn "DEBUG: drained after cancel: $drain" if $ENV{SMAK_DEBUG};
                    }
                };
            }
            # Don't clear cancel_requested here - let unified_cli handle it
            # so it knows to continue rather than exit
            print "\nCtrl-C - Cancelling ongoing builds...\n";
            STDOUT->flush();
            return -2;  # Had output, will trigger prompt redraw
        }

        my $had_output = 0;
        my $now = time();

        # Check auto-rescan watcher for file change events
        if ($watcher_socket) {
            $watcher_socket->blocking(0);
            while (my $event = <$watcher_socket>) {
                chomp $event;

                # Parse event: "OP:PID:PATH"
                if ($event =~ /^(\w+):\d+:(.+)$/) {
                    my ($op, $path) = ($1, $2);

                    if ($op eq 'DELETE' || $op eq 'MODIFY' || $op eq 'CREATE') {
                        # Mark target as stale
                        $stale_targets_cache{$path} = time();
                        # Deduplicate: only show each file change once per second
                        if (!exists $recent_file_notifications{$path} ||
                            $now - $recent_file_notifications{$path} >= 1) {
                            print "\r\033[K[auto-rescan] $path $op detected\n";
                            $recent_file_notifications{$path} = $now;
                            reprompt();
                            $had_output = 1;
                        }
                    }
                }
            }
        }

        return $had_output unless defined $socket;

        my $select = IO::Select->new($socket);

        while ($select->can_read(0)) {
            my $notif = <$socket>;
            unless (defined $notif) {
                # Socket closed - clean up
                warn "DEBUG: Socket closed in check_notifications\n" if $ENV{SMAK_DEBUG};
                $socket = undef;
                return 1;
            }
            chomp $notif;
            if ($notif =~ /^WATCH:(.+)$/) {
                my $file = $1;
                # Deduplicate: only show each file change once per second
                if (!exists $recent_file_notifications{$file} ||
                    $now - $recent_file_notifications{$file} >= 1) {
                    print "\r\033[K[File changed: $file]\n";
                    $recent_file_notifications{$file} = $now;
                    reprompt();
                    $had_output = 1;
                }
            } elsif ($notif =~ /^OUTPUT (.*)$/) {
                # Asynchronous job output
                print "\r\033[K$1\n";
                reprompt();
                $had_output = 1;
            } elsif ($notif =~ /^ERROR (.*)$/) {
                print "\r\033[KERROR: $1\n";
                reprompt();
                $had_output = 1;
            } elsif ($notif =~ /^WARN (.*)$/) {
                print "\r\033[KWARN: $1\n";
                reprompt();
                $had_output = 1;
            } elsif ($notif =~ /^JOB_COMPLETE (.+?) (\d+)$/) {
                # Asynchronous job completion notification
                my ($target, $exit_code) = ($1, $2);
                if ($exit_code == 0) {
                    print "\r\033[K[✓ Completed: $target]\n";
                } else {
                    print "\r\033[K[✗ Failed: $target (exit $exit_code)]\n";
                }
                reprompt();
                $had_output = 1;
            } elsif ($notif =~ /^WATCH_STARTED|^WATCH_/) {
                last;  # End of watch notification batch
            } elsif ($notif =~ /^STALE:|^STALE_END|^FILES_END|^TASKS_END|^PROGRESS_END/) {
                # End markers for various queries - don't display
                last;
            }
        }

        # Clean up old notification timestamps (older than 5 seconds)
        for my $file (keys %recent_file_notifications) {
            if ($now - $recent_file_notifications{$file} > 5) {
                delete $recent_file_notifications{$file};
            }
        }

        # Return whether we had output (SmakCli will redraw the line if needed)
        return $had_output;
    };

    # Create SmakCli handler with tab completion and async notification support
    my $cli = SmakCli->new(
        prompt => $prompt,
        get_prompt => sub { $busy ? "[busy]" : $prompt },
        is_busy => sub { $busy },
        socket => $socket,
        check_notifications => $check_notifications,
    );

    # Main command loop using character-by-character input with tab completion
    my $line;

    $interactive = 1;
    while (!$exit_requested && !$detached) {
        # Read line with SmakCli (handles tab completion, history, async notifications)
        $line = $cli->readline();
        unless (defined $line) {
            # EOF (Ctrl-D) or Ctrl-C
	    if ($SmakCli::cancel_requested) { # Ctrl-C
	        $SmakCli::cancel_requested = 0; # clear it
		next;  # Return to prompt, don't exit
	    }
            last;
        }

        $line =~ s/^\s+|\s+$//g;
        next if $line eq '';

        # Handle comments (lines starting with #)
        next if $line =~ /^#/;

        # Handle shell command escape (!)
        if ($line =~ /^!(.+)$/) {
            my $shell_cmd = $1;
            $shell_cmd =~ s/^\s+//;  # Trim leading whitespace

            # Execute in sub-shell using pipe
            if (my $pid = open(my $cmd_fh, '-|', '/bin/sh', '-c', "{ $shell_cmd\n} 2>&1")) {
                while (my $output = <$cmd_fh>) {
                    print $output;
                }
                close($cmd_fh);
                my $exit_code = $? >> 8;
                if ($exit_code != 0) {
                    print STDERR "Command exited with code $exit_code\n";
                }
            } else {
                print STDERR "Failed to execute command: $!\n";
            }
            next;
        }

        my @words = split(/\s+/, $line);
        my $cmd = shift @words;

        # Expand globs for file-oriented commands
        if ($cmd =~ /^(rm|touch|dirty|ignore)$/) {
            my @expanded;
            for my $word (@words) {
                my @matches = glob($word);
                if (@matches) {
                    push @expanded, @matches;
                } else {
                    # No matches - keep original (might be a literal filename)
                    push @expanded, $word;
                }
            }
            @words = @expanded;
        }

        # Dispatch commands
        dispatch_command($cmd, \@words, \%opts, {
            socket => \$socket,
            server_pid => \$server_pid,
            watch_enabled => \$watch_enabled,
            exit_requested => \$exit_requested,
            detached => \$detached,
            watcher_pid => \$watcher_pid,
            watcher_socket => \$watcher_socket,
        });

        # Check for async notifications that arrived during command execution
        $check_notifications->();

        # If reprompt was requested, show prompt before next readline
        # But suppress when busy (jobs running)
        if ($SmakCli::reprompt_requested) {
            $SmakCli::reprompt_requested = 0;
            unless ($busy) {
                print $prompt;
                STDOUT->flush();
            }
        }
    }

    $interactive = 0;

    # Cleanup: shutdown auto-rescan watcher if running
    if ($watcher_pid) {
        print $watcher_socket "SHUTDOWN\n" if $watcher_socket;
        waitpid($watcher_pid, 0);
        close($watcher_socket) if $watcher_socket;
    }

    # Cleanup on exit
    if ($detached) {
        # Detach was requested (explicit detach command only, not Ctrl-C)
        $SmakCli::cli_owner = -1;  # Mark CLI as unowned
        # Tell job-server to linger (don't exit on disconnect)
        if ($socket) {
            print $socket "DETACH\n";
            $socket->flush();
            # Shut down write side so job-server sees clean EOF (not RST)
            $socket->shutdown(1);  # SHUT_WR
            # Brief pause for job-server to process DETACH before we close
            select(undef, undef, undef, 0.1);
            close($socket);
            $socket = undef;
            $Smak::job_server_socket = undef;
        }
        if ($own_server) {
            print "Detaching from CLI (job server $Smak::job_server_pid still running)...\n";
        } else {
            print "Detaching from job server...\n";
        }
    }
    elsif ($exit_requested) {
        # Always shut down the server when quitting (even when attached)
        if ($socket) {
            print "Shutting down job server...\n";
            print $socket "SHUTDOWN\n";
            my $ack = <$socket>;
        }
	$ret = "stop";
    }
    else {
        # EOF on input (script ended, pipe closed) - shut down cleanly
        if ($socket) {
            print $socket "SHUTDOWN\n";
            my $ack = <$socket>;
        }
	$ret = "stop";
    }

    return $ret;
}

sub reprompt()
{
    # Send SIGWINCH to wake up readline and trigger redraw
    if ($busy) {
	$rp_pending++;
    } else {
	my $pid = $SmakCli::cli_owner;
	kill 'WINCH', $pid if ($pid >= 0);
    }
}

sub esc_expr {
    my ($x) = @_;

    if ($x =~ /\".*\"/) { # double quote for eval
	$x = "'$x'";
    }

    return $x;
}

# Command dispatcher
sub dispatch_command {
    my ($cmd, $words, $opts, $state) = @_;

    my $socket = ${$state->{socket}};
    my $server_pid = ${$state->{server_pid}};

    # Command dispatch table
    if ($cmd eq 'quit' || $cmd eq 'exit' || $cmd eq 'q') {
        ${$state->{exit_requested}} = 1;

    } elsif ($cmd eq 'detach') {
        ${$state->{detached}} = 1;

    } elsif ($cmd eq 'help' || $cmd eq 'h' || $cmd eq '?') {
        show_unified_help();

    } elsif ($cmd eq 'build' || $cmd eq 'b') {
        cmd_build($words, $socket, $opts, $state);

    } elsif ($cmd eq 'dry-run' || $cmd eq 'dry' || $cmd eq 'n') {
        cmd_dry_run($words, $socket);

    } elsif ($cmd eq 'rebuild') {
        cmd_rebuild($words, $socket, $opts);

    } elsif ($cmd eq 'watch' || $cmd eq 'w') {
        cmd_watch($socket, $state);

    } elsif ($cmd eq 'unwatch') {
        cmd_unwatch($socket, $state);

    } elsif ($cmd eq 'tasks' || $cmd eq 't') {
        cmd_tasks($socket);

    } elsif ($cmd eq 'status') {
        cmd_status($socket);

    } elsif ($cmd eq 'progress') {
        cmd_progress($words, $socket);

    } elsif ($cmd eq 'files' || $cmd eq 'f') {
        cmd_files($socket);

    } elsif ($cmd eq 'stale') {
        cmd_stale($socket);

    } elsif ($cmd eq 'dirty') {
        cmd_dirty($words, $socket);

    } elsif ($cmd eq 'touch') {
        cmd_touch($words, $socket);

    } elsif ($cmd eq 'rm') {
        cmd_rm($words, $socket);

    } elsif ($cmd eq 'ignore') {
        cmd_ignore($words, $socket);

    } elsif ($cmd eq 'needs') {
        cmd_needs($words, $socket);

    } elsif ($cmd eq 'list' || $cmd eq 'l') {
        cmd_list($words, $socket);

    } elsif ($cmd eq 'vars' || $cmd eq 'v') {
        cmd_vars($words, $socket);

    } elsif ($cmd eq 'deps' || $cmd eq 'd') {
        cmd_deps($words, $socket);

    } elsif ($cmd eq 'btree' || $cmd eq 'bt') {
        cmd_btree($words, $socket);

    } elsif ($cmd eq 'vpath') {
        cmd_vpath($words, $socket);

    } elsif ($cmd eq 'start') {
        cmd_start($words, $opts, $state);

    } elsif ($cmd eq 'stop') {
        cmd_stop($words, $opts, $state);

    } elsif ($cmd eq 'kill') {
        cmd_kill($socket);

    } elsif ($cmd eq 'restart') {
        cmd_restart($words, $socket, $opts);

    } elsif ($cmd eq 'auto-retry') {
        cmd_auto_retry($words, $opts, $state);

    } elsif ($cmd eq 'assume') {
        cmd_assume($words, $socket);

    } elsif ($cmd eq 'reset') {
        cmd_reset($words, $socket);

    } elsif ($cmd eq 'rescan') {
        cmd_rescan($words, $socket, $state);

    } elsif ($cmd eq 'expect') {
        cmd_expect($words);

    } elsif ($cmd eq 'eval') {
        # Evaluate Perl expression
        my $expr = "";
	my $punc = "";
	foreach my $x (@$words) {
	    $expr .= $punc.esc_expr($x); $punc=" ";
	}
        my $result = eval $expr;
        if ($@) {
            print "Error: $@\n";
        } else {
            print "$result\n" if defined $result;
        }

    } elsif ($cmd eq 'add-rule') {
        # Add a new rule to the Makefile
        if (@$words < 3) {
            print "Usage: add-rule <target> <deps> <rule>\n";
            print "  Add a new rule (rule text can use \\n and \\t)\n";
        } else {
            my ($target, $deps, $rule_text) = ($words->[0], $words->[1], join(' ', @$words[2..$#$words]));
            # Handle escape sequences
            $rule_text =~ s/\\n/\n/g;
            $rule_text =~ s/\\t/\t/g;
            # Ensure each line starts with a tab (Makefile requirement)
            $rule_text = join("\n", map { /^\t/ ? $_ : "\t$_" } split(/\n/, $rule_text));
            add_rule($target, $deps, $rule_text);
            print "Added rule for '$target'\n";
        }

    } elsif ($cmd eq 'mod-rule' || $cmd eq 'modify-rule') {
        # Modify an existing rule
        if (@$words < 2) {
            print "Usage: mod-rule <target> <rule>\n";
            print "  Modify the rule for a target (rule text can use \\n and \\t)\n";
        } else {
            my ($target, $rule_text) = ($words->[0], join(' ', @$words[1..$#$words]));
            # Handle escape sequences
            $rule_text =~ s/\\n/\n/g;
            $rule_text =~ s/\\t/\t/g;
            # Ensure each line starts with a tab
            $rule_text = join("\n", map { /^\t/ ? $_ : "\t$_" } split(/\n/, $rule_text));
            modify_rule($target, $rule_text);
            print "Modified rule for '$target'\n";
        }

    } elsif ($cmd eq 'mod-deps' || $cmd eq 'modify-deps') {
        # Modify dependencies for a target
        if (@$words < 2) {
            print "Usage: mod-deps <target> <deps>\n";
            print "  Modify the dependencies for a target\n";
        } else {
            my ($target, $deps) = ($words->[0], join(' ', @$words[1..$#$words]));
            modify_deps($target, $deps);
            print "Modified dependencies for '$target'\n";
        }

    } elsif ($cmd eq 'del-rule' || $cmd eq 'delete-rule') {
        # Delete a rule
        if (@$words < 1) {
            print "Usage: del-rule <target>\n";
            print "  Delete a rule for a target\n";
        } else {
            my $target = $words->[0];
            delete_rule($target);
            print "Deleted rule for '$target'\n";
        }

    } elsif ($cmd eq 'source') {
        # Execute commands from script file (nestable)
        if (@$words == 0) {
            print "Usage: source <file>\n";
            print "  Execute commands from a script file (supports nesting)\n";
        } else {
            my $script_file = $words->[0];
            # Call the execute_script_file function from main package
            # Note: This requires execute_script_file to be available
            eval {
                main::execute_script_file($script_file);
            };
            if ($@) {
                print "Error executing script: $@\n";
            }
        }

    } elsif ($cmd eq 'bench' || $cmd eq 'benchmark') {
        # Benchmark worker communication latency
        if (!$job_server_socket) {
            print "Not connected to job server. Use 'start' first.\n";
        } else {
            print $job_server_socket "BENCHMARK\n";
        }

    } else {
        print "Unknown command: $cmd (try 'help')\n";
    }

    return 0;
}

sub show_unified_help {
    print <<'HELP';
Available commands:
  build <target>      Build the specified target (or default if none given)
  dry-run <target>    Show what commands would be executed (aliases: dry, n)
  rebuild [-auto] <t> Rebuild only if stale (-auto rebuilds all matching pattern)
  watch, w            Monitor file changes from FUSE filesystem
  unwatch             Stop monitoring file changes
  tasks, t            List pending and active tasks
  status              Show job server status
  progress            Show detailed job progress
  files, f            List tracked file modifications (FUSE)
  stale               Show targets that need rebuilding (FUSE)
  rescan              Rescan timestamps and mark stale targets
  rescan -auto        Enable periodic auto-rescan (every 2s)
  rescan -noauto      Disable auto-rescan
  dirty <file>        Mark a file as out-of-date (dirty)
  touch <file>        Update file timestamp and mark dirty
  rm <file>           Remove file (saves to .{file}.prev) and mark dirty
  ignore <file>       Ignore a file for dependency checking
  ignore -none        Clear all ignored files
  ignore              List ignored files and directories
  expect <path>       Check if path exists (exit with error if not)
  needs <file>        Show which targets depend on a file
  list [pattern]      List all targets (optionally matching pattern)
  vars [pattern]      Show all variables (optionally matching pattern)
  deps <target>       Show dependencies for target
  btree [opts] [target] - Show layered build tree with status colors
                        -html[=file]    Generate HTML output (default: btree.html)
                        -launch[=browser] Open in browser (default: xdg-open)
                        Colors: green=ok, red=stale, blue=dirty
  vpath <file>        Test vpath resolution for a file
  add-rule <t> <d> <r> Add a new rule (rule text can use \n and \t)
  mod-rule <t> <r>    Modify the rule for a target
  mod-deps <t> <d>    Modify the dependencies for a target
  del-rule <t>        Delete a rule for a target
  start [N]           Start job server with N workers (if not running)
  kill                Kill all workers
  restart [N]         Restart workers (optionally specify count)
  bench, benchmark    Benchmark worker communication latency
  detach              Detach from CLI, leave job server running
  help, h, ?          Show this help
  quit, exit, q       Exit CLI (shuts down server if owned, else disconnects)
  ! <command>         Execute shell command in sub-shell
  eval <expr>         Evaluate Perl expression
  source <file>       Execute commands from file (nestable)

Keyboard shortcuts:
  Ctrl-C              Cancel ongoing builds and return to prompt
  Ctrl-D              EOF - exits CLI (same as 'quit')

Behavior notes:
  - 'quit' always shuts down the job server (even when attached)
  - 'detach' disconnects from CLI but leaves job server running
  - Ctrl-C cancels running builds without exiting the CLI
  - Lines starting with '#' are treated as comments and ignored

Examples:
  build all           Build the 'all' target
  build               Build the default target
  rebuild -auto *.o   Rebuild all stale .o files
  list task           List targets matching 'task'
  deps foo.o          Show dependencies for foo.o
  expect build/out    Check if build/out exists (error if not)
  watch               Enable file change monitoring
  restart 8           Restart workers with 8 workers
HELP
}

sub enable_cli {
    my ($yes) = @_;
    $SmakCli::enabled = $yes && ! $busy; 
}

# Command handlers - work in both standalone and attached modes

# Ask a running job server for the makefile's default goal.
sub query_default_target {
    my ($socket) = @_;
    return '' unless $socket;
    print $socket "DEFAULT_TARGET\n";
    $socket->flush();
    my $sel = IO::Select->new($socket);
    my $deadline = time() + 5;
    while (time() < $deadline && $sel->can_read($deadline - time())) {
        my $line = <$socket>;
        return '' unless defined $line;
        return $1 if $line =~ /^DEFAULT_TARGET (\S*)/;
    }
    return '';
}

sub cmd_build {
    my ($words, $socket, $opts, $state) = @_;

    $busy = 1;

    my @targets = @$words;
    if (@targets == 0) {
        # Build default target (an attached CLI asks the job server for it)
        my $default = get_default_target() || query_default_target($socket);
        if ($default) {
            @targets = ($default);
            print "Building default target: $default\n";
        } else {
            print "No default target found.\n";
            $busy = 0;
            return;
        }
    }

    if ($socket) {
        # Job server mode - submit jobs and wait for completion
        $job_server_socket = $socket unless $job_server_socket;

        use IO::Select;
        use Cwd 'getcwd';
        my $cwd = getcwd();

        for my $target (@targets) {
            my $build_start_time = time();

            # Submit the job to job server
            print $socket "SUBMIT_JOB\n";
            print $socket "$target\n";
            print $socket "$cwd\n";
            print $socket "true\n";  # Composite target placeholder
            $socket->flush();

            # Wait for job completion, processing output as it arrives
            my $select = IO::Select->new($socket);
            my $job_done = 0;
            my $cancelled = 0;
            my $exit_code = 0;
            my $timeout = 300;  # 5 minute timeout
            my $deadline = time() + $timeout;
            my $read_buf = '';  # sysread line buffer (avoids Perl buffered I/O vs select bug)

            while (!$job_done && !$cancelled && time() < $deadline) {
                # Check for Ctrl-C cancel request
                if ($SmakCli::cancel_requested) {
                    print "\nCtrl-C - Cancelling build...\n";
                    print $socket "KILL_WORKERS\n";
                    $socket->flush();
                    $SmakCli::cancel_requested = 0;
                    $cancelled = 1;
                    last;
                }

                # Read from job server using sysread to avoid Perl buffered I/O issue:
                # select() checks kernel buffer, but <> reads into Perl's buffer;
                # if <> drains the kernel in one read, subsequent select() won't
                # report the socket as readable even though lines wait in Perl's buffer.
                if ($select->can_read(0.1) || length($read_buf)) {
                    if ($select->can_read(0)) {
                        my $data;
                        my $n = sysread($socket, $data, 65536);
                        unless ($n) {
                            print "Connection to job server lost\n";
                            $exit_code = 1;
                            last;
                        }
                        $read_buf .= $data;
                    }

                    # Process all complete lines in the buffer
                    while ($read_buf =~ s/^(.*?)\n//) {
                        my $response = $1;
                        $response =~ s/\r$//;

                        if ($response =~ /^OUTPUT (.*)$/) {
                            print "$1\n";
                        } elsif ($response =~ /^ERROR (.*)$/) {
                            print STDERR "ERROR: $1\n";
                        } elsif ($response =~ /^WARN (.*)$/) {
                            print STDERR "WARN: $1\n";
                        } elsif ($response =~ /^JOB_COMPLETE\s+(\S+)\s+(\d+)$/) {
                            my ($completed_target, $code) = ($1, $2);
                            # Stop when we get completion for our requested target
                            # Use flexible matching: exact match, or target at end of path
                            if ($completed_target eq $target ||
                                $completed_target =~ /(?:^|\/)$target$/) {
                                $job_done = 1;
                                $exit_code = $code;
                            }
                        } elsif ($response =~ /^IDLE\s+(\d+)\s+([\d.]+)$/) {
                            # IDLE means all work is complete
                            my ($idle_exit, $idle_time) = ($1, $2);
                            # Only accept IDLE from after we started this build
                            if ($idle_time >= $build_start_time) {
                                $job_done = 1;
                                $exit_code = $idle_exit;
                            }
                        }
                        last if $job_done;
                    }
                }
            }

            # Handle timeout
            if (!$job_done && !$cancelled && time() >= $deadline) {
                print STDERR "Build timed out after ${timeout}s\n";
                $exit_code = 1;
            }

            my $elapsed = time() - $build_start_time;
            if ($cancelled) {
                print "Build cancelled\n";
                last;
            } elsif ($exit_code != 0) {
                printf "✗ Build failed: $target (%.2fs)\n", $elapsed;
                last;
            } else {
                printf "✓ Build succeeded: $target (%.2fs)\n", $elapsed;
            }
        }
    } else {
        # No job server - build sequentially
        print "(Building in sequential mode - use 'start' for parallel builds)\n";
        for my $target (@targets) {
            my $build_start_time = time();
            eval {
                build_target($target);
            };
            my $elapsed = time() - $build_start_time;
            if ($@) {
                printf "✗ Build failed: $target (%.2fs)\n", $elapsed;
                print STDERR $@;
                last;
            } else {
                printf "✓ Build succeeded: $target (%.2fs)\n", $elapsed;
            }
        }
    }

    $busy = 0;
}

sub cmd_dry_run {
    my ($words, $socket) = @_;

    my @targets = @$words;
    if (@targets == 0) {
        my $default = get_default_target();
        if ($default) {
            @targets = ($default);
            print "Dry-run for default target: $default\n";
        } else {
            print "No default target found.\n";
            print "Usage: dry-run <target>\n";
            return;
        }
    }

    # Fork a child process for dry-run so state changes are discarded
    # This prevents polluting the job-server's state
    my $pid = fork();
    if (!defined $pid) {
        print STDERR "Error: fork failed: $!\n";
        return;
    }

    if ($pid == 0) {
        # Child process - run dry-run via build_target (respects $dry_run_mode) and exit
        local $dry_run_mode = 1;
        for my $target (@targets) {
            print "Commands that would be executed for: $target\n";
            print "-" x 60 . "\n";
            eval {
                build_target($target);
            };
            if ($@) {
                print STDERR "Error: $@\n";
            }
            print "-" x 60 . "\n";
        }
        STDOUT->flush();
        exit(0);  # Exit child - state changes are discarded
    } else {
        # Parent process - wait for child to complete
        waitpid($pid, 0);
    }
}

sub cmd_rebuild {
    my ($words, $socket, $opts) = @_;

    if (!$socket) {
        print "Job server not running. Use 'start' to enable.\n";
        return;
    }

    # Check for -auto flag
    my $auto = 0;
    my @targets;
    for my $word (@$words) {
        if ($word eq '-auto') {
            $auto = 1;
        } else {
            push @targets, $word;
        }
    }

    if (@targets == 0) {
        print "Usage: rebuild [-auto] <target|pattern>\n";
        print "  -auto: Automatically rebuild stale targets matching pattern\n";
        return;
    }

    if ($auto) {
        # Auto mode: find and rebuild all stale targets matching the pattern
        my $pattern = $targets[0];

        # Expand glob pattern to find matching files
        my @matching_files = glob($pattern);

        if (@matching_files == 0) {
            print "No files match pattern '$pattern'\n";
            return;
        }

        # Check which ones are stale
        my @stale_targets;
        for my $file (@matching_files) {
            print $socket "IS_STALE:$file\n";
            my $response = <$socket>;
            if ($response && $response =~ /^STALE:yes/) {
                push @stale_targets, $file;
            }
        }

        if (@stale_targets == 0) {
            print "No stale targets found matching '$pattern'\n";
            return;
        }

        print "Found " . scalar(@stale_targets) . " stale target(s), rebuilding...\n";
        for my $target (@stale_targets) {
            print "Rebuilding $target...\n";
            cmd_build([$target], $socket, $opts, {exit_requested => \0});
        }
    } else {
        # Normal mode: rebuild single target
        my $target = $targets[0];
        print $socket "IS_STALE:$target\n";
        my $response = <$socket>;
        if ($response && $response =~ /^STALE:yes/) {
            print "Target '$target' is stale, rebuilding...\n";
            cmd_build([$target], $socket, $opts, {exit_requested => \0});
        } elsif ($response && $response =~ /^STALE:no/) {
            print "Target '$target' is up-to-date, skipping rebuild.\n";
        } else {
            print "Could not determine if target is stale.\n";
        }
    }
}

sub cmd_watch {
    my ($socket, $state) = @_;

    if (!$socket) {
        print "Job server not running. Use 'start' to enable.\n";
        return;
    }

    # Check if socket is still connected
    if (!$socket->connected()) {
        print "Connection to job server lost. Use 'start' to reconnect.\n";
        ${$state->{socket}} = undef;
        return;
    }

    print $socket "WATCH_START\n";
    $socket->flush();

    # Wait for response from job server
    my $response = <$socket>;
    if ($response) {
        chomp $response;
        if ($response eq 'WATCH_STARTED') {
            ${$state->{watch_enabled}} = 1;
            print "Watch mode enabled (FUSE file change notifications active)\n";
        } elsif ($response =~ /^WATCH_UNAVAILABLE/) {
            print "Watch mode unavailable: $response\n";
            print "FUSE filesystem monitoring is not available.\n";
            print "File changes will not be detected automatically.\n";
        } else {
            print "Unexpected response: $response\n";
        }
    } else {
        print "No response from job server (connection lost)\n";
        print "Use 'start' to reconnect or 'quit' to exit.\n";
        ${$state->{socket}} = undef;
    }
}

sub cmd_unwatch {
    my ($socket, $state) = @_;

    if (!$socket) {
        print "Job server not running.\n";
        return;
    }

    print $socket "WATCH_STOP\n";
    ${$state->{watch_enabled}} = 0;
    print "Watch mode disabled\n";
}

sub cmd_tasks {
    my ($socket) = @_;

    if (!$socket) {
        print "Job server not running.\n";
        return;
    }

    print $socket "LIST_TASKS\n";
    while (my $response = <$socket>) {
        chomp $response;
        last if $response eq 'TASKS_END';
        print "$response\n";
    }
}

sub cmd_status {
    my ($socket) = @_;

    if (!$socket) {
        print "Job server not running.\n";
        return;
    }

    print $socket "STATUS\n";
    while (my $response = <$socket>) {
        chomp $response;
        last if $response eq 'STATUS_END';
        next if $response eq 'STATUS_START';  # Skip start marker
        print "$response\n";
    }
}

sub cmd_progress {
    my ($words, $socket) = @_;

    if (!$socket) {
        print "Job server not running.\n";
        return;
    }

    my $op = join(' ', @$words);
    print $socket "IN_PROGRESS $op\n";
    while (my $response = <$socket>) {
        chomp $response;
        last if $response eq 'PROGRESS_END';
        print "$response\n";
    }
}

sub cmd_files {
    my ($socket) = @_;

    if (!$socket) {
        print "Job server not running.\n";
        return;
    }

    print $socket "LIST_FILES\n";
    while (my $response = <$socket>) {
        chomp $response;
        last if $response eq 'FILES_END';
        print "$response\n";
    }
}

sub cmd_stale {
    my ($socket) = @_;

    if ($socket) {
        # Job server running - use full FUSE-based stale detection
        print $socket "LIST_STALE\n";
        my $count = 0;
        while (my $response = <$socket>) {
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
            my $label = $count == 1 ? "target" : "targets";
            print "\n$count $label need rebuilding\n";
        }
    } else {
        # No job server - show targets from stale cache and dirty files
        my $found_stale = 0;

        if (keys %Smak::stale_targets_cache) {
            print "Stale targets (need rebuilding):\n";
            for my $target (sort keys %Smak::stale_targets_cache) {
                print "  $target\n";
            }
            print "\n" . (scalar keys %Smak::stale_targets_cache) . " stale target(s)\n";
            $found_stale = 1;
        }

        if (keys %Smak::dirty_files) {
            print "\nFiles marked dirty:\n";
            for my $file (sort keys %Smak::dirty_files) {
                print "  $file\n";
            }
            print "\n" . (scalar keys %Smak::dirty_files) . " file(s) marked dirty\n";
            $found_stale = 1;
        }

        if (!$found_stale) {
            print "No stale targets (nothing needs rebuilding)\n";
        }
        print "\n(Use 'start' to enable file change monitoring via FUSE)\n";
    }
}

sub cmd_dirty {
    my ($words, $socket) = @_;

    if (@$words == 0) {
        print "Usage: dirty <file>\n";
        print "  Marks a file as out-of-date (dirty)\n";
        return;
    }

    my $file = $words->[0];

    if ($socket) {
        # Job server running - send command via socket
        print $socket "MARK_DIRTY:$file\n";
    } else {
        # No job server - modify global %dirty_files directly
        $Smak::dirty_files{$file} = 1;
    }

    print "Marked '$file' as dirty (out-of-date)\n";
}

sub cmd_touch {
    my ($words, $socket) = @_;

    if (@$words == 0) {
        print "Usage: touch <file> [<file2> ...]\n";
        print "  Updates file timestamps and marks as dirty for rebuild\n";
        return;
    }

    for my $file (@$words) {
        # Touch the file (create if doesn't exist, update timestamp if it does)
        if (-e $file) {
            # Update timestamp
            my $now = time();
            utime($now, $now, $file) or warn "Failed to touch '$file': $!\n";
            print "Updated timestamp: $file\n";
        } else {
            # Create empty file
            if (open(my $fh, '>', $file)) {
                close($fh);
                print "Created: $file\n";
            } else {
                warn "Failed to create '$file': $!\n";
                next;
            }
        }

        # Mark as dirty so targets that depend on it will rebuild
        if ($socket) {
            print $socket "MARK_DIRTY:$file\n";
        } else {
            $Smak::dirty_files{$file} = 1;
        }
    }
}

sub cmd_rm {
    my ($words, $socket) = @_;

    if (@$words == 0) {
        print "Usage: rm <file> [<file2> ...]\n";
        print "  Removes files (moves to .{file}.prev for comparison) and marks dirty\n";
        return;
    }

    for my $file (@$words) {
        unless (-e $file) {
            print "File not found: $file\n";
            next;
        }

        # Generate backup filename: .{basename}.prev in same directory
        my $backup = $file;
        $backup =~ s{([^/]+)$}{.$1.prev};

        # Move file to backup
        if (rename($file, $backup)) {
            print "Removed: $file (saved as $backup)\n";
        } else {
            warn "Failed to remove '$file': $!\n";
            next;
        }

        # Mark as dirty so targets that depend on it will rebuild
        if ($socket) {
            print $socket "MARK_DIRTY:$file\n";
        } else {
            $Smak::dirty_files{$file} = 1;
        }
    }
}

sub cmd_ignore {
    my ($words, $socket) = @_;

    # Special handling for -none to clear all ignored files
    if (@$words == 1 && $words->[0] eq '-none') {
        %Smak::ignored_files = ();
        print "Cleared all ignored files\n";
        return;
    }

    # List ignored files if no arguments
    if (@$words == 0) {
        # Show ignored directories from SMAK_IGNORE_DIRS
        if (@Smak::ignore_dirs) {
            print "Ignored directories (from SMAK_IGNORE_DIRS):\n";
            for my $dir (sort @Smak::ignore_dirs) {
                my $status = "";
                if (exists $Smak::ignore_dir_mtimes{$dir}) {
                    $status = " (mtime=" . $Smak::ignore_dir_mtimes{$dir} . ")";
                } else {
                    $status = " (not found)";
                }
                print "  $dir$status\n";
            }
            print "\n" . (scalar @Smak::ignore_dirs) . " director(ies) ignored\n\n";
        } else {
            print "No ignored directories (set SMAK_IGNORE_DIRS to ignore system directories)\n\n";
        }

        # Show ignored files
        if (keys %Smak::ignored_files) {
            print "Ignored files:\n";
            for my $file (sort keys %Smak::ignored_files) {
                print "  $file\n";
            }
            print "\n" . (scalar keys %Smak::ignored_files) . " file(s) ignored\n";
        } else {
            print "No files are currently ignored\n";
        }
        print "\nUsage: ignore <file>    - Ignore a file for dependency checking\n";
        print "       ignore -none     - Clear all ignored files\n";
        print "       Set SMAK_IGNORE_DIRS environment variable to ignore directories\n";
        return;
    }

    # Mark file as ignored
    my $file = $words->[0];
    $Smak::ignored_files{$file} = 1;
    print "Ignoring '$file' for dependency checking\n";
    print "Targets depending on this file will not be rebuilt based on its timestamp\n";
}

sub cmd_assume {
    my ($words, $socket) = @_;

    # List assumed targets if no arguments
    if (@$words == 0) {
        if (keys %Smak::assumed_targets) {
            print "Assumed targets (marked as already built):\n";
            for my $target (sort keys %Smak::assumed_targets) {
                print "  $target\n";
            }
            print "\n" . (scalar keys %Smak::assumed_targets) . " target(s) assumed\n";
        } else {
            print "No targets are currently assumed\n";
        }
        print "\nUsage: assume <target>  - Mark target as already built (skip building it)\n";
        print "       assume -clear    - Clear all assumed targets\n";
        return;
    }

    if ($words->[0] eq '-clear') {
        %Smak::assumed_targets = ();
        print "Cleared all assumed targets\n";
        return;
    }

    # Mark target as assumed (already built)
    my $target = $words->[0];
    $Smak::assumed_targets{$target} = 1;
    print "Assuming target '$target' is already built\n";
    print "This target will be treated as satisfied even if it doesn't exist\n";
}

sub cmd_reset {
    my ($words, $socket) = @_;

    if ($socket) {
        # Job server running - send reset command
        print "Resetting build state...\n";
        print $socket "RESET\n";
        my $response = <$socket>;
        chomp $response if $response;
        print "$response\n" if $response;
    } else {
        print "Job server not running. Build state cleared.\n";
    }
}

sub cmd_rescan {
    my ($words, $socket, $state) = @_;

    my $auto = 0;
    my $noauto = 0;
    if (@$words > 0 && $words->[0] eq '-auto') {
        $auto = 1;
    } elsif (@$words > 0 && $words->[0] eq '-noauto') {
        $noauto = 1;
    }

    if ($socket) {
        # Job server running - send rescan command
        print "Rescanning timestamps...\n" unless ($auto || $noauto);
        my $cmd = $auto ? "RESCAN_AUTO\n" : $noauto ? "RESCAN_NOAUTO\n" : "RESCAN\n";
        print $socket $cmd;
        my $response = <$socket>;
        chomp $response if $response;
        print "$response\n" if $response;
    } else {
        # Job server not running
        if ($auto) {
            # Enable auto-rescan with background watcher (no job server needed)
            my $watcher_pid_ref = $state->{watcher_pid} if $state;
            my $watcher_socket_ref = $state->{watcher_socket} if $state;

            if ($watcher_pid_ref && $watcher_socket_ref) {
                my $watcher_pid = $$watcher_pid_ref;
                if (!$watcher_pid) {
                    # Create socketpair for bidirectional communication
                    use Socket;
                    socketpair(my $parent_sock, my $child_sock, AF_UNIX, SOCK_STREAM, PF_UNSPEC)
                        or die "socketpair failed: $!";

                    $parent_sock->autoflush(1);
                    $child_sock->autoflush(1);

                    $watcher_pid = fork();
                    die "fork failed: $!" unless defined $watcher_pid;

                    if ($watcher_pid == 0) {
                        # Child process - run watcher
                        close($parent_sock);
                        auto_rescan_watcher($child_sock, \$makefile);
                        exit 0;  # Should never reach here
                    } else {
                        # Parent process - keep parent socket
                        close($child_sock);
                        $$watcher_pid_ref = $watcher_pid;
                        $$watcher_socket_ref = $parent_sock;
                        print "Auto-rescan enabled (background watcher PID $watcher_pid)\n";
                    }
                } else {
                    print "Auto-rescan already enabled (PID $watcher_pid)\n";
                }
            } else {
                # No state tracking available - fall back to message
                if ($ENV{SMAK_FUSE_DETECTED}) {
                    print "Note: Auto-rescan is disabled on FUSE filesystems (use 'unwatch' then 'rescan -auto' if needed)\n";
                } else {
                    print "Auto-rescan enabled (will activate when job server starts)\n";
                }
            }
        } elsif ($noauto) {
            # Disable auto-rescan and shutdown watcher
            my $watcher_pid_ref = $state->{watcher_pid} if $state;
            my $watcher_socket_ref = $state->{watcher_socket} if $state;

            if ($watcher_pid_ref && $watcher_socket_ref) {
                my $watcher_pid = $$watcher_pid_ref;
                my $watcher_socket = $$watcher_socket_ref;
                if ($watcher_pid) {
                    print $watcher_socket "SHUTDOWN\n" if $watcher_socket;
                    waitpid($watcher_pid, 0);
                    close($watcher_socket) if $watcher_socket;
                    $$watcher_pid_ref = undef;
                    $$watcher_socket_ref = undef;
                    print "Auto-rescan disabled.\n";
                } else {
                    print "Auto-rescan not running.\n";
                }
            } else {
                print "Auto-rescan disabled\n";
            }
        } else {
            # Basic rescan - just note that job server is needed for full functionality
            print "Job server not running. Start with -j option for full rescan functionality.\n";
        }
    }
}

sub cmd_expect {
    my ($words) = @_;

    if (@$words == 0) {
        print "Usage: expect <path>\n";
        print "  Checks if path exists. Exits with error code 1 if not found.\n";
        return;
    }

    my $path = $words->[0];
    unless (-e $path) {
        print STDERR "ERROR: Expected path not found: $path\n";
        exit(1);
    }

    print "Path exists: $path\n";
}

sub cmd_needs {
    my ($words, $socket) = @_;

    if (@$words == 0) {
        print "Usage: needs <file>\n";
        print "  Shows which targets depend on the specified file\n";
        return;
    }

    my $file = $words->[0];

    if ($socket) {
        # Job server running - use socket protocol
        print $socket "NEEDS:$file\n";
        $socket->flush() if $socket->can('flush');

        my $count = 0;
        my $got_end = 0;
        while (my $response = <$socket>) {
            chomp $response;
            if ($response eq 'NEEDS_END') {
                $got_end = 1;
                last;
            }
            if ($response =~ /^NEEDS:(.+)$/) {
                print "  $1\n";
                $count++;
            }
        }
        print "\n$count target(s) depend on '$file'\n" if $got_end;
    } else {
        # No job server - search dependencies directly
        use Cwd 'getcwd';
        use File::Basename;
        my $cwd = getcwd();

        my @reverse_deps;
        my $file_basename = basename($file);

        # Search through all dependency types
        for my $dep_hash (\%fixed_deps, \%pattern_deps, \%pseudo_deps) {
            for my $key (keys %$dep_hash) {
                # Key format: "Makefile\ttarget"
                next unless $key =~ /^[^\t]+\t(.+)$/;
                my $target = $1;

                my @deps = @{$dep_hash->{$key} || []};

                # Expand variables in dependencies
                @deps = map {
                    my $dep = $_;
                    while ($dep =~ /\$MV\{([^}]+)\}/) {
                        my $var = $1;
                        my $val = $MV{$var} // '';
                        $dep =~ s/\$MV\{\Q$var\E\}/$val/;
                    }
                    if ($dep =~ /\s/) {
                        split /\s+/, $dep;
                    } else {
                        $dep;
                    }
                } @deps;
                @deps = grep { $_ ne '' } @deps;

                # Apply vpath resolution
                @deps = map { resolve_vpath($_, $cwd) } @deps;

                # Check if file is in dependencies (match exact, basename, or suffix)
                for my $dep (@deps) {
                    # Try exact match, basename match, or suffix match
                    if ($dep eq $file ||
                        basename($dep) eq $file_basename ||
                        $dep =~ /\Q$file\E$/) {
                        push @reverse_deps, $target;
                        last;
                    }
                }
            }
        }

        # Also check targets by pattern (e.g., foo.C -> foo.C.o or foo.o)
        if ($file =~ /^(.+)\.(c|cc|cpp|C|cxx|c\+\+)$/) {
            my $base = $1;
            my $ext = $2;

            # Search all targets for those matching the source file pattern
            for my $dep_hash (\%fixed_deps, \%fixed_rule, \%pattern_deps, \%pattern_rule) {
                for my $key (keys %$dep_hash) {
                    next unless $key =~ /^[^\t]+\t(.+)$/;
                    my $target = $1;

                    # Check if target looks like it's built from this source
                    # Match patterns: foo.C.o, foo.o, */foo.C.o, */foo.o
                    if ($target =~ /\Q$file\E\.o$/ ||                        # foo.C.o
                        $target =~ /\Q$base\E\.o$/ ||                         # foo.o
                        basename($target) eq "$file.o" ||                     # basename/foo.C.o
                        basename($target) eq "$base.o") {                     # basename/foo.o
                        push @reverse_deps, $target unless grep { $_ eq $target } @reverse_deps;
                    }
                }
            }
        }

        if (@reverse_deps) {
            print "Targets that depend on '$file':\n";
            for my $target (sort @reverse_deps) {
                print "  $target\n";
            }
            print "\n" . (scalar @reverse_deps) . " target(s) depend on '$file'\n";
        } else {
            print "No targets depend on '$file'\n";
        }
    }
}

sub cmd_list {
    my ($words, $socket) = @_;

    if (!$socket) {
        print "Job server not running.\n";
        return;
    }

    my $pattern = @$words > 0 ? $words->[0] : '';
    print $socket "LIST_TARGETS $pattern\n";
    while (my $response = <$socket>) {
        chomp $response;
        last if $response eq 'TARGETS_END';
        print "$response\n";
    }
}

sub cmd_vars {
    my ($words, $socket) = @_;

    if (!$socket) {
        print "Job server not running.\n";
        return;
    }

    my $pattern = @$words > 0 ? $words->[0] : '';
    print $socket "LIST_VARS $pattern\n";
    while (my $response = <$socket>) {
        chomp $response;
        last if $response eq 'VARS_END';
        print "$response\n";
    }
}

sub cmd_deps {
    my ($words, $socket) = @_;

    if (@$words == 0) {
        print "Usage: deps <target>\n";
        return;
    }

    my $target = $words->[0];

    if ($socket) {
        # Job server running - use socket protocol
        print $socket "SHOW_DEPS $target\n";
        while (my $response = <$socket>) {
            chomp $response;
            last if $response eq 'DEPS_END';
            print "$response\n";
        }
    } else {
        # No job server - call show_dependencies directly
        show_dependencies($target);
    }
}

sub cmd_btree {
    my ($words, $socket) = @_;

    # Parse options: btree [-html[=file]] [-launch[=browser]] [target]
    my $html_file;
    my $launch_browser;
    my $target;

    for my $arg (@$words) {
        if ($arg =~ /^-html(?:=(.+))?$/) {
            $html_file = $1 // 'btree.html';
        } elsif ($arg =~ /^-launch(?:=(.+))?$/) {
            $launch_browser = $1 // 'xdg-open';
            $html_file //= 'btree.html';  # -launch implies -html
        } elsif (!defined $target) {
            $target = $arg;
        }
    }

    if (!defined $target) {
        $target = get_default_target();
        if (!defined $target) {
            print "No default target defined.\n";
            print "Usage: btree [-html[=file]] [-launch[=browser]] [target]\n";
            return;
        }
        print "Using default target: $target\n";
    }

    # Collect targets by running a dry-run with capture mode
    # This reuses build_target's full logic (recursive make, backtick expansion, etc.)
    my %captured_info;
    {
        my $capture_file = "/tmp/btree_capture_$$.dat";

        my $pid = fork();
        if (!defined $pid) {
            print "Cannot fork for dry-run: $!\n";
            return;
        }

        if ($pid == 0) {
            # Child: dry-run with capture
            open(STDOUT, '>', '/dev/null');
            local $dry_run_mode = 1;
            local $capture_targets = {};
            eval { build_target($target); };
            use Storable;
            Storable::nstore($capture_targets, $capture_file);
            exit(0);
        } else {
            waitpid($pid, 0);
            if (-f $capture_file) {
                use Storable;
                my $ref = Storable::retrieve($capture_file);
                %captured_info = %$ref if $ref;
                unlink($capture_file);
            }
        }
    }

    # Build dependency graph from captured data
    my %all_targets;
    my %target_info;
    for my $tgt (keys %captured_info) {
        my $info = $captured_info{$tgt};
        $all_targets{$tgt} = $info->{deps} || [];
        $target_info{$tgt} = {
            rule => $info->{expanded_rule} || $info->{rule} || '',
            exec_dir => $info->{exec_dir} || '.',
            siblings => $info->{siblings} || [],
            compound_parent => '',
        };
    }

    print "Collected " . scalar(keys %all_targets) . " targets from dry-run\n";
    my %tgt_layer;  # target => layer

    # Compute layers: layer = max(layer of deps) + 1
    my $compute;
    $compute = sub {
        my ($tgt) = @_;
        return $tgt_layer{$tgt} if exists $tgt_layer{$tgt};

        my $deps = $all_targets{$tgt} || [];
        if (@$deps == 0) {
            return $tgt_layer{$tgt} = 0;
        }

        my $max = -1;
        for my $d (@$deps) {
            next unless exists $all_targets{$d};
            my $l = $compute->($d);
            $max = $l if $l > $max;
        }
        return $tgt_layer{$tgt} = $max + 1;
    };
    $compute->($_) for keys %all_targets;

    # Group by layer
    my @layers;
    my $max_layer = 0;
    for my $tgt (keys %tgt_layer) {
        my $l = $tgt_layer{$tgt};
        $layers[$l] //= [];
        push @{$layers[$l]}, $tgt;
        $max_layer = $l if $l > $max_layer;
    }

    if (@layers == 0) {
        print "No buildable targets for: $target\n";
        return;
    }

    # Helper to get target status: 'ok' (green), 'stale' (red), 'dirty' (blue)
    my $get_status = sub {
        my ($tgt) = @_;
        # Check if marked dirty
        if (exists $stale_targets_cache{$tgt}) {
            return 'dirty';
        }
        # Check if file exists and is up-to-date
        if (-e $tgt) {
            my $tgt_mtime = (Time::HiRes::stat($tgt))[9];
            my $deps = $all_targets{$tgt} || [];
            for my $dep (@$deps) {
                if (-e $dep) {
                    my $dep_mtime = (Time::HiRes::stat($dep))[9];
                    if ($dep_mtime > $tgt_mtime) {
                        return 'stale';
                    }
                }
            }
            return 'ok';
        }
        return 'stale';  # Doesn't exist, needs building
    };

    # ANSI color codes
    my %colors = (
        ok    => "\033[32m",  # green
        stale => "\033[31m",  # red
        dirty => "\033[34m",  # blue
        reset => "\033[0m",
    );

    # Get target info for HTML - use captured data from dry-run, fall back to static tables
    my $get_target_info = sub {
        my ($tgt) = @_;
        my $key = "$makefile\t$tgt";
        my %info = (target => $tgt);

        # Use captured data from dry-run if available (has properly expanded rules)
        if (exists $target_info{$tgt}) {
            $info{rule} = $target_info{$tgt}{rule};
            $info{exec_dir} = $target_info{$tgt}{exec_dir} || '.';
            $info{siblings} = $target_info{$tgt}{siblings} || [];
            $info{compound_parent} = $target_info{$tgt}{compound_parent} || '';
            $info{post_build} = $target_info{$tgt}{post_build} || '';
        } else {
            # Fall back to static rule tables
            if (exists $fixed_rule{$key}) {
                $info{rule} = $fixed_rule{$key};
            } elsif (exists $pattern_rule{$key}) {
                my $rule_ref = $pattern_rule{$key};
                $info{rule} = ref($rule_ref) eq 'ARRAY' ? $rule_ref->[0] : $rule_ref;
            }

            # Derive exec_dir from target path
            if ($tgt =~ m{^(.+)/[^/]+$}) {
                $info{exec_dir} = $1;
            } else {
                $info{exec_dir} = '.';
            }
        }

        # Get deps from dry-run capture
        $info{deps} = $all_targets{$tgt} || [];

        # File info
        if (-e $tgt) {
            my @stat = stat($tgt);
            $info{exists} = 1;
            $info{mtime} = $stat[9];
            $info{size} = $stat[7];
        } else {
            $info{exists} = 0;
        }

        # Post-build hook (use local target_info first, fall back to global)
        $info{post_build} //= $post_build{$tgt} // '';

        return \%info;
    };

    # Generate HTML output
    if ($html_file) {
        open(my $fh, '>', $html_file) or do {
            print "Cannot write to $html_file: $!\n";
            return;
        };

        print $fh <<'HTML_HEAD';
<!DOCTYPE html>
<html>
<head>
<title>Build Tree</title>
<style>
body { font-family: monospace; margin: 20px; background: #1e1e1e; color: #d4d4d4; }
h1, h2 { color: #569cd6; }
.layer { margin: 20px 0; padding: 10px; border: 1px solid #3c3c3c; border-radius: 5px; }
.layer-title { font-weight: bold; color: #dcdcaa; margin-bottom: 10px; }
.target { padding: 5px 10px; margin: 2px 0; cursor: pointer; border-radius: 3px; }
.target:hover { background: #2d2d2d; }
.ok { color: #4ec9b0; }
.stale { color: #f14c4c; }
.dirty { color: #569cd6; }
.indicator { color: #808080; margin-right: 5px; }
.info-panel { display: none; position: fixed; top: 50px; right: 20px; width: 400px;
              background: #252526; border: 1px solid #3c3c3c; border-radius: 5px;
              padding: 15px; max-height: 80vh; overflow-y: auto; }
.info-panel.visible { display: block; }
.info-panel h3 { color: #dcdcaa; margin-top: 0; }
.info-panel pre { background: #1e1e1e; padding: 10px; border-radius: 3px;
                  overflow-x: auto; white-space: pre-wrap; }
.info-panel .label { color: #569cd6; }
.close-btn { float: right; cursor: pointer; color: #808080; }
.close-btn:hover { color: #d4d4d4; }
.legend { margin-bottom: 20px; }
.legend span { margin-right: 20px; }
</style>
</head>
<body>
<h1>Build Tree: TARGET_PLACEHOLDER</h1>
<div class="legend">
  <span class="ok">&#9679; OK (up-to-date)</span>
  <span class="stale">&#9679; Stale (needs rebuild)</span>
  <span class="dirty">&#9679; Dirty (marked for rebuild)</span>
</div>
<div id="info-panel" class="info-panel">
  <span class="close-btn" onclick="hideInfo()">&times;</span>
  <h3 id="info-target"></h3>
  <div id="info-content"></div>
</div>
HTML_HEAD

        # Close and reopen to write the actual content
        close($fh);
        open($fh, '>', $html_file) or die;

        my $html_head = <<'HTML_HEAD';
<!DOCTYPE html>
<html>
<head>
<title>Build Tree</title>
<style>
body { font-family: monospace; margin: 20px; background: #1e1e1e; color: #d4d4d4; }
h1, h2 { color: #569cd6; }
.layer { margin: 20px 0; padding: 10px; border: 1px solid #3c3c3c; border-radius: 5px; }
.layer-title { font-weight: bold; color: #dcdcaa; margin-bottom: 10px; }
.target { padding: 5px 10px; margin: 2px 0; cursor: pointer; border-radius: 3px; }
.target:hover { background: #2d2d2d; }
.ok { color: #4ec9b0; }
.stale { color: #f14c4c; }
.dirty { color: #569cd6; }
.indicator { color: #808080; margin-right: 5px; }
.info-panel { display: none; position: fixed; top: 50px; right: 20px; width: 400px;
              background: #252526; border: 1px solid #3c3c3c; border-radius: 5px;
              padding: 15px; max-height: 80vh; overflow-y: auto; }
.info-panel.visible { display: block; }
.info-panel h3 { color: #dcdcaa; margin-top: 0; }
.info-panel pre { background: #1e1e1e; padding: 10px; border-radius: 3px;
                  overflow-x: auto; white-space: pre-wrap; }
.info-panel .label { color: #569cd6; }
.close-btn { float: right; cursor: pointer; color: #808080; }
.close-btn:hover { color: #d4d4d4; }
.legend { margin-bottom: 20px; }
.legend span { margin-right: 20px; }
</style>
</head>
<body>
HTML_HEAD
        print $fh $html_head;
        print $fh "<h1>Build Tree: " . _html_escape($target) . "</h1>\n";
        print $fh qq{<div class="legend">\n};
        print $fh qq{  <span class="ok">&#9679; OK (up-to-date)</span>\n};
        print $fh qq{  <span class="stale">&#9679; Stale (needs rebuild)</span>\n};
        print $fh qq{  <span class="dirty">&#9679; Dirty (marked for rebuild)</span>\n};
        print $fh qq{</div>\n};
        print $fh qq{<div id="info-panel" class="info-panel">\n};
        print $fh qq{  <span class="close-btn" onclick="hideInfo()">&times;</span>\n};
        print $fh qq{  <h3 id="info-target"></h3>\n};
        print $fh qq{  <div id="info-content"></div>\n};
        print $fh qq{</div>\n};

        # Build target info database for JavaScript
        print $fh "<script>\nvar targetInfo = {\n";
        for my $tgt (keys %all_targets) {
            my $info = $get_target_info->($tgt);
            my $status = $get_status->($tgt);
            my $escaped_tgt = $tgt;
            $escaped_tgt =~ s/'/\\'/g;
            print $fh "  '$escaped_tgt': {\n";
            print $fh "    status: '$status',\n";
            print $fh "    exists: " . ($info->{exists} ? 'true' : 'false') . ",\n";
            print $fh "    size: " . ($info->{size} // 0) . ",\n";
            print $fh "    mtime: " . ($info->{mtime} // 0) . ",\n";
            print $fh "    deps: [" . join(", ", map { "'" . _html_escape($_) . "'" } @{$info->{deps}}) . "],\n";
            my $exec_dir = $info->{exec_dir} // '.';
            $exec_dir =~ s/'/\\'/g;
            print $fh "    execDir: '$exec_dir',\n";
            # Add siblings (for compound targets)
            my @siblings = @{$info->{siblings} || []};
            print $fh "    siblings: [" . join(", ", map { "'" . _html_escape($_) . "'" } @siblings) . "],\n";
            # Add compound parent (for sibling targets)
            my $compound = $info->{compound_parent} // '';
            $compound =~ s/'/\\'/g;
            print $fh "    compoundParent: '$compound',\n";
            my $rule = $info->{rule} // '';
            $rule =~ s/\\/\\\\/g;
            $rule =~ s/'/\\'/g;
            $rule =~ s/\n/\\n/g;
            print $fh "    rule: '$rule',\n";
            my $post_build = $info->{post_build} // '';
            $post_build =~ s/\\/\\\\/g;
            $post_build =~ s/'/\\'/g;
            print $fh "    postBuild: '$post_build'\n";
            print $fh "  },\n";
        }
        print $fh "};\n";

        print $fh <<'HTML_SCRIPT';
function showInfo(target) {
  var info = targetInfo[target];
  if (!info) return;
  document.getElementById('info-target').textContent = target;
  var html = '<p><span class="label">Status:</span> <span class="' + info.status + '">' + info.status + '</span></p>';
  if (info.exists) {
    html += '<p><span class="label">Size:</span> ' + info.size + ' bytes</p>';
    html += '<p><span class="label">Modified:</span> ' + new Date(info.mtime * 1000).toLocaleString() + '</p>';
  } else {
    html += '<p><span class="label">File:</span> does not exist</p>';
  }
  if (info.execDir && info.execDir !== '.') {
    html += '<p><span class="label">Execution directory:</span> ' + info.execDir + '</p>';
  }
  if (info.compoundParent) {
    html += '<p><span class="label">Built by compound target:</span> <span onclick="showInfo(\'' + info.compoundParent + '\')" style="cursor:pointer;text-decoration:underline">' + info.compoundParent + '</span></p>';
  }
  if (info.siblings && info.siblings.length > 1) {
    html += '<p><span class="label">Multi-output siblings:</span></p><ul>';
    info.siblings.forEach(function(s) {
      var sinfo = targetInfo[s];
      var cls = sinfo ? sinfo.status : 'stale';
      html += '<li class="' + cls + '" onclick="showInfo(\'' + s + '\')" style="cursor:pointer">' + s + '</li>';
    });
    html += '</ul>';
  }
  if (info.deps.length > 0) {
    html += '<p><span class="label">Dependencies:</span></p><ul>';
    info.deps.forEach(function(d) {
      var dinfo = targetInfo[d];
      var cls = dinfo ? dinfo.status : 'stale';
      html += '<li class="' + cls + '" onclick="showInfo(\'' + d + '\')" style="cursor:pointer">' + d + '</li>';
    });
    html += '</ul>';
  }
  if (info.rule) {
    html += '<p><span class="label">Build command:</span></p><pre>' + info.rule.replace(/</g, '&lt;') + '</pre>';
  }
  if (info.postBuild) {
    html += '<p><span class="label">Post-build:</span></p><pre>' + info.postBuild.replace(/</g, '&lt;') + '</pre>';
  }
  document.getElementById('info-content').innerHTML = html;
  document.getElementById('info-panel').classList.add('visible');
}
function hideInfo() {
  document.getElementById('info-panel').classList.remove('visible');
}
</script>
HTML_SCRIPT

        print $fh "<p>Build order: Layer 0 builds first, layer $max_layer builds last.</p>\n";

        my $total = 0;
        for my $layer (0 .. $max_layer) {
            next unless $layers[$layer] && @{$layers[$layer]};
            my @targets = sort @{$layers[$layer]};
            my $count = scalar @targets;
            $total += $count;

            print $fh qq{<div class="layer">\n};
            print $fh qq{<div class="layer-title">Layer $layer};
            print $fh " (builds first)" if $layer == 0;
            print $fh " [$count target" . ($count == 1 ? "" : "s") . "]</div>\n";

            for my $t (@targets) {
                my $status = $get_status->($t);
                my $indicator = "";
                if ($t =~ /&/) { $indicator = "[compound]"; }  # Multi-output target
                elsif ($t =~ /\.a$/) { $indicator = "[lib]"; }
                elsif ($t =~ /\.o$/) { $indicator = "[obj]"; }
                elsif ($t =~ /\.(c|cpp|cc|cxx)$/) { $indicator = "[src]"; }
                elsif ($t =~ /\.(h|hpp)$/) { $indicator = "[hdr]"; }
                elsif (-x $t || $t =~ /^bin\//) { $indicator = "[exe]"; }

                my $escaped = _html_escape($t);
                my $js_escaped = $t;
                $js_escaped =~ s/'/\\'/g;
                print $fh qq{<div class="target $status" onclick="showInfo('$js_escaped')">};
                print $fh qq{<span class="indicator">$indicator</span>} if $indicator;
                print $fh "$escaped</div>\n";
            }
            print $fh "</div>\n";
        }

        print $fh "<p>Total: $total targets in " . ($max_layer + 1) . " layers</p>\n";
        print $fh "</body>\n</html>\n";
        close($fh);

        print "HTML output written to: $html_file\n";

        if ($launch_browser) {
            system("$launch_browser $html_file &");
            print "Launched browser: $launch_browser\n";
        }
        return;
    }

    # Terminal output with colors
    print "Build tree for: $target\n";
    print "=" x 60 . "\n";
    print "Legend: $colors{ok}green=ok$colors{reset}, $colors{stale}red=stale$colors{reset}, $colors{dirty}blue=dirty$colors{reset}\n";
    print "Build order: Layer 0 builds first, layer $max_layer builds last.\n";

    my $total = 0;
    for my $layer (0 .. $max_layer) {
        next unless $layers[$layer] && @{$layers[$layer]};

        my @targets = sort @{$layers[$layer]};
        my $count = scalar @targets;
        $total += $count;

        print "\nLayer $layer";
        print " (builds first)" if $layer == 0;
        print " [$count target" . ($count == 1 ? "" : "s") . "]:\n";

        for my $t (@targets) {
            my $status = $get_status->($t);
            my $color = $colors{$status} // '';
            my $reset = $colors{reset};

            my $indicator = "";
            if ($t =~ /&/) {
                $indicator = "[compound] ";  # Multi-output target
            } elsif ($t =~ /\.a$/) {
                $indicator = "[lib] ";
            } elsif ($t =~ /\.o$/) {
                $indicator = "[obj] ";
            } elsif ($t =~ /\.(c|cpp|cc|cxx)$/) {
                $indicator = "[src] ";
            } elsif ($t =~ /\.(h|hpp)$/) {
                $indicator = "[hdr] ";
            } elsif (-x $t || $t =~ /^bin\//) {
                $indicator = "[exe] ";
            }
            print "  $color$indicator$t$reset\n";
        }
    }

    print "\n" . "=" x 60 . "\n";
    print "Total: $total targets in " . ($max_layer + 1) . " layers\n";
}

# Helper for HTML escaping
sub _html_escape {
    my ($str) = @_;
    $str =~ s/&/&amp;/g;
    $str =~ s/</&lt;/g;
    $str =~ s/>/&gt;/g;
    $str =~ s/"/&quot;/g;
    return $str;
}

sub cmd_vpath {
    my ($words, $socket) = @_;

    if (@$words == 0) {
        print "Usage: vpath <file>\n";
        return;
    }

    if (!$socket) {
        print "Job server not running.\n";
        return;
    }

    my $file = $words->[0];
    print $socket "VPATH $file\n";
    my $response = <$socket>;
    print "$response" if $response;
}

sub cmd_start {
    my ($words, $opts, $state) = @_;

    my $socket = ${$state->{socket}};
    my $num_workers = @$words > 0 ? $words->[0] : 1;

    if ($socket) {
        # Server already running - add workers
        print "Adding $num_workers worker(s) to job server...\n";
        print $socket "ADD_WORKER $num_workers\n";
        my $response = <$socket>;
        chomp $response if $response;
        print "$response\n" if $response;
        return;
    }

    # No server running - start new one
    my $num_jobs = @$words > 0 ? $words->[0] : ($opts->{jobs} || 1);
    my $wait = $opts->{wait} // 0;

    print "Starting job server with $num_jobs workers" . ($wait ? " (waiting for workers)" : " (async)") . "...\n";

    # Set global $jobs variable before calling start_job_server
    # (start_job_server doesn't take parameters, it uses the global)
    my $old_jobs = $jobs;
    $jobs = $num_jobs;

    # Start the job server with error handling
    eval {
        require Smak;  # Make sure we have access to start_job_server
        Smak::start_job_server($wait);
    };

    if ($@) {
        # Restore old jobs value on error
        $jobs = $old_jobs;
        print "Failed to start job server: $@\n";
        return;
    }

    # Check if job server actually started
    if (!$Smak::job_server_socket) {
        # Restore old jobs value on failure
        $jobs = $old_jobs;
        print "Failed to start job server (no socket created)\n";
        return;
    }

    # Update state
    ${$state->{socket}} = $Smak::job_server_socket;
    ${$state->{server_pid}} = $Smak::job_server_pid;

    print "Job server started (PID: $Smak::job_server_pid)\n";
}

sub cmd_stop {
    my ($words, $opts, $state) = @_;

    my $socket = ${$state->{socket}};
    if (!$socket) {
        print "Job server not running.\n";
        return;
    }

    my $num_workers = @$words > 0 ? $words->[0] : 1;
    print "Removing $num_workers worker(s) from job server...\n";
    print $socket "REMOVE_WORKER $num_workers\n";
    my $response = <$socket>;
    chomp $response if $response;
    print "$response\n" if $response;
}

sub cmd_auto_retry {
    my ($words, $opts, $state) = @_;

    if (@$words == 0) {
        # Show current patterns
        if (@Smak::auto_retry_patterns) {
            print "Auto-retry enabled for patterns:\n";
            for my $pattern (@Smak::auto_retry_patterns) {
                print "  $pattern\n";
            }
        } else {
            print "No auto-retry patterns configured.\n";
            print "Usage: auto-retry *.cc *.hh  - Enable auto-retry for matching files\n";
            print "       auto-retry -clear      - Clear all patterns\n";
        }
        return;
    }

    if ($words->[0] eq '-clear') {
        @Smak::auto_retry_patterns = ();
        %Smak::retry_counts = ();
        print "Cleared all auto-retry patterns.\n";
        return;
    }

    # Add patterns
    for my $pattern (@$words) {
        push @Smak::auto_retry_patterns, $pattern unless grep { $_ eq $pattern } @Smak::auto_retry_patterns;
    }
    print "Auto-retry enabled for: " . join(", ", @$words) . "\n";
    print "Matching files will be automatically retried once if they fail.\n";
}

sub cmd_kill {
    my ($socket) = @_;

    if (!$socket) {
        print "Job server not running.\n";
        return;
    }

    print "Killing all workers...\n";
    print $socket "KILL_WORKERS\n";
    my $response = <$socket>;
    chomp $response if $response;
    print "$response\n" if $response;
}

sub cmd_restart {
    my ($words, $socket, $opts) = @_;

    if (!$socket) {
        print "Job server not running.\n";
        return;
    }

    my $count = @$words > 0 ? $words->[0] : ($opts->{jobs} || 1);
    print "Restarting workers with $count workers...\n";
    print $socket "RESTART_WORKERS $count\n";
    my $response = <$socket>;
    chomp $response if $response;
    print "$response\n" if $response;
}


sub perform_auto_rescan {
    my ($last_mtimes_ref, $OUT) = @_;
    my $stale_count = 0;

    # Get targets that have been built (from rules hash)
    my %targets_to_check;

    # Access package variables
    our %fixed_rule;
    our %is_phony;
    our %stale_targets_cache;

    # Check all rules for targets that exist as files
    for my $key (keys %fixed_rule) {
        my ($mf, $target) = split(/\t/, $key, 2);
        next unless $target;

        # Skip phony targets
        next if exists $is_phony{$target};
        next if is_conventional_phony($target);

        $targets_to_check{$target} = 1 if -e $target;
    }

    # Check each target for changes
    for my $target (keys %targets_to_check) {
        my $current_mtime = (stat($target))[9];

        if (!-e $target) {
            # File was deleted
            if (exists $last_mtimes_ref->{$target}) {
                $stale_count++;
                delete $last_mtimes_ref->{$target};
                # Mark as stale in cache
                $stale_targets_cache{$target} = time();
                print STDERR "  [auto-rescan] Marked stale (deleted): $target\n" if $ENV{SMAK_DEBUG};
            }
        } elsif (!exists $last_mtimes_ref->{$target}) {
            # New file - track it
            $last_mtimes_ref->{$target} = $current_mtime;
        } elsif ($current_mtime != $last_mtimes_ref->{$target}) {
            # File was modified
            $stale_count++;
            $last_mtimes_ref->{$target} = $current_mtime;
            # Mark as stale in cache
            $stale_targets_cache{$target} = time();
            print STDERR "  [auto-rescan] Marked stale (modified): $target\n" if $ENV{SMAK_DEBUG};
        }
    }

    return $stale_count;
}

sub auto_rescan_watcher {
    my ($socket, $makefile_ref, $parent_pid) = @_;

    # Set process name for visibility in smak-ps
    use Sys::Hostname;
    my $hostname = hostname() || 'local';
    $parent_pid //= getppid();  # Use parent PID if not passed
    set_process_name("smak-scan for $hostname:$parent_pid");

    # Run at lower priority to avoid interfering with builds
    eval { setpriority(0, 0, 10); };  # Nice +10 (lower priority)

    # Track file mtimes
    my %last_mtimes;
    my %watched_targets;  # Targets we're actively watching

    # Get initial list of targets from makefile
    our %fixed_rule;
    our %is_phony;

    # Populate initial watch list with non-phony file targets
    for my $key (keys %fixed_rule) {
        my ($mf, $target) = split(/\t/, $key, 2);
        next unless $target;
        next if exists $is_phony{$target};
        next if is_conventional_phony($target);

        if (-e $target) {
            $watched_targets{$target} = 1;
            $last_mtimes{$target} = (stat($target))[9];
        }
    }

    $socket->autoflush(1);

    # Main watcher loop
    while (1) {
        # Check for commands from parent using select (avoid eof() issues with non-blocking)
        my $select = IO::Select->new($socket);
        while ($select->can_read(0)) {  # Non-blocking check
            my $cmd = <$socket>;
            unless (defined $cmd) {
                # Actual EOF - parent closed socket
                exit 0;
            }
            chomp $cmd;

            if ($cmd eq 'SHUTDOWN') {
                exit 0;
            } elsif ($cmd eq 'STDIO_NULL') {
                open(STDIN, '<', '/dev/null');
                open(STDOUT, '>', '/dev/null');
                open(STDERR, '>', '/dev/null');
            } elsif ($cmd =~ /^WATCH:(.+)$/) {
                my $target = $1;
                $watched_targets{$target} = 1;
                if (-e $target) {
                    $last_mtimes{$target} = (stat($target))[9];
                }
            } elsif ($cmd =~ /^UNWATCH:(.+)$/) {
                my $target = $1;
                delete $watched_targets{$target};
                delete $last_mtimes{$target};
            }
        }

        # Scan watched targets for changes
        for my $target (keys %watched_targets) {
            if (!-e $target) {
                # File was deleted
                if (exists $last_mtimes{$target}) {
                    $socket->blocking(1);
                    print $socket "DELETE:$$:$target\n";
                    delete $last_mtimes{$target};
                }
            } else {
                # File exists - check if modified
                my $current_mtime = (stat($target))[9];
                if (!exists $last_mtimes{$target}) {
                    # Newly appeared
                    $last_mtimes{$target} = $current_mtime;
                    $socket->blocking(1);
                    print $socket "CREATE:$$:$target\n";
                } elsif ($current_mtime != $last_mtimes{$target}) {
                    # Modified
                    $last_mtimes{$target} = $current_mtime;
                    $socket->blocking(1);
                    print $socket "MODIFY:$$:$target\n";
                }
            }
        }

        # Sleep ~1 second between scans (low CPU usage)
        sleep 1;
    }
}

sub run_standalone_scanner {
    my (@watch_paths) = @_;

    use IO::Socket::INET;
    use IO::Select;
    use File::Spec;
    use File::Basename;
    use Cwd 'abs_path';

    # Convert paths to absolute
    my @abs_paths;
    my %path_map;  # Maps absolute paths back to original
    for my $path (@watch_paths) {
        my $abs_path = abs_path($path) || File::Spec->rel2abs($path);
        push @abs_paths, $abs_path;
        $path_map{$abs_path} = $path;
        if (! -e $path) {
            warn "Warning: Path does not exist: $path\n";
        }
    }

    # Check for FUSE monitoring
    my %fuse_sockets;  # mountpoint => socket
    my %fuse_paths;    # path => mountpoint
    my %polling_paths; # Paths that need polling

    for my $abs_path (@abs_paths) {
        my $dir = -d $abs_path ? $abs_path : dirname($abs_path);

        if (my ($mountpoint, $fuse_port, $server, $remote_path) = detect_fuse_monitor($dir)) {
            # Check if we already connected to this mountpoint
            if (!exists $fuse_sockets{$mountpoint}) {
                my $socket = IO::Socket::INET->new(
                    PeerHost => '127.0.0.1',
                    PeerPort => $fuse_port,
                    Proto    => 'tcp',
                    Timeout  => 5,
                );
                if ($socket) {
                    $socket->autoflush(1);
                    $fuse_sockets{$mountpoint} = $socket;
                    print STDERR "Connected to FUSE monitor for $mountpoint (port $fuse_port)\n";
                } else {
                    warn "Warning: Could not connect to FUSE monitor on port $fuse_port: $!\n";
                    $polling_paths{$abs_path} = 1;
                }
            }
            $fuse_paths{$abs_path} = $mountpoint if exists $fuse_sockets{$mountpoint};
        } else {
            $polling_paths{$abs_path} = 1;
        }
    }

    # Track file mtimes for polling paths
    my %last_mtimes;
    for my $abs_path (keys %polling_paths) {
        if (-e $abs_path) {
            $last_mtimes{$abs_path} = (stat($abs_path))[9];
        }
    }

    my $pid = $$;

    # Set up select for FUSE sockets
    my $select = IO::Select->new();
    for my $socket (values %fuse_sockets) {
        $select->add($socket);
    }

    # Track inode to path mapping for FUSE events
    my %inode_to_path;

    # Main scanner loop (runs until interrupted)
    while (1) {
        # Check FUSE sockets with small timeout
        my @ready = $select->can_read(0.5);

        for my $socket (@ready) {
            my $line = <$socket>;
            unless (defined $line) {
                # FUSE monitor disconnected
                print STDERR "FUSE monitor disconnected\n";
                $select->remove($socket);
                # Move paths from this socket to polling
                for my $path (keys %fuse_paths) {
                    my $mp = $fuse_paths{$path};
                    if ($fuse_sockets{$mp} == $socket) {
                        delete $fuse_paths{$path};
                        $polling_paths{$path} = 1;
                        $last_mtimes{$path} = (stat($path))[9] if -e $path;
                    }
                }
                next;
            }
            chomp $line;

            # Parse FUSE event: OP:PID:INODE or INO:INODE:PATH
            if ($line =~ /^(\w+):(\d+):(.+)$/) {
                my ($op, $arg1, $arg2) = ($1, $2, $3);

                if ($op eq 'INO') {
                    # Inode-to-path mapping
                    my ($inode, $fuse_path) = ($arg1, $arg2);
                    $inode_to_path{$inode} = $fuse_path;
                } elsif ($op =~ /^(DELETE|MODIFY|CREATE)$/) {
                    my $inode = $arg2;
                    my $fuse_path = $inode_to_path{$inode} || "inode:$inode";

                    # Check if this path is in our watch list
                    for my $abs_path (keys %fuse_paths) {
                        # Simple check - if the FUSE path ends with our watched file
                        my $watch_file = File::Spec->abs2rel($abs_path, '/');
                        if ($fuse_path =~ /\Q$watch_file\E$/ || $abs_path eq $fuse_path) {
                            my $orig_path = $path_map{$abs_path};
                            print "$op:$pid:$orig_path (via FUSE)\n";
                            STDOUT->flush();
                        }
                    }
                }
            }
        }

        # Poll non-FUSE paths
        for my $abs_path (keys %polling_paths) {
            my $orig_path = $path_map{$abs_path};
            if (!-e $abs_path) {
                # File was deleted
                if (exists $last_mtimes{$abs_path}) {
                    print "DELETE:$pid:$orig_path\n";
                    STDOUT->flush();
                    delete $last_mtimes{$abs_path};
                }
            } else {
                # File exists - check if modified
                my $current_mtime = (stat($abs_path))[9];
                if (!defined $current_mtime) {
                    # stat failed, file disappeared between -e check and stat
                    next;
                }
                if (!exists $last_mtimes{$abs_path}) {
                    # Newly appeared
                    $last_mtimes{$abs_path} = $current_mtime;
                    print "CREATE:$pid:$orig_path\n";
                    STDOUT->flush();
                } elsif ($current_mtime != $last_mtimes{$abs_path}) {
                    # Modified
                    $last_mtimes{$abs_path} = $current_mtime;
                    print "MODIFY:$pid:$orig_path\n";
                    STDOUT->flush();
                }
            }
        }

        # Sleep briefly if we're only polling (FUSE has already waited in select)
        sleep 0.5 if keys %polling_paths;
    }
}

sub interactive_debug {
    my ($OUT,$input) = @_ ;
    my $term = Term::ReadLine->new('smak');
    my $have_input = defined $input;
    my $exit_after_one = $have_input;  # Exit after one command if input was provided
    if (! defined $OUT) {
	$OUT = $term->OUT || \*STDOUT;
    }

    # Set interactive flag so Ctrl-C doesn't exit
    local $interactive = 1;

    # Auto-rescan state
    my $auto_rescan_enabled = 0;
    my $watcher_pid;
    my $watcher_socket;

    # Check if stdin is a TTY (interactive) or piped (scripted)
    my $is_tty = -t STDIN;

    # Only show welcome message if interactive
    if ($is_tty) {
        print $OUT "Interactive smak debugger. Type 'help' for commands.\n";
        $OUT->flush() if $OUT->can('flush');
    }

    while (1) {
        if (!$have_input) {
            # Print prompt before waiting for input (only in TTY mode)
            if ($is_tty) {
                print $OUT $prompt;
                $OUT->flush() if $OUT->can('flush');
                STDOUT->flush();
            }
            # Use select() with timeout to allow periodic checks
            my $rin = '';
            vec($rin, fileno(STDIN), 1) = 1;

            # Add watcher socket to select if auto-rescan is enabled
            if ($watcher_socket) {
                vec($rin, fileno($watcher_socket), 1) = 1;
            }

            my $timeout = 60.0;  # 60s timeout (watcher handles auto-rescan timing)
            my $nfound = select(my $rout = $rin, undef, undef, $timeout);

            if ($nfound > 0) {
                # Check if watcher has events
                if ($watcher_socket && vec($rout, fileno($watcher_socket), 1)) {
                    # Process watcher events
                    $watcher_socket->blocking(0);
                    while (my $event = <$watcher_socket>) {
                        chomp $event;

                        # Parse event: "OP:PID:PATH"
                        if ($event =~ /^(\w+):\d+:(.+)$/) {
                            my ($op, $path) = ($1, $2);

                            if ($op eq 'DELETE' || $op eq 'MODIFY') {
                                # Mark target as stale
                                $stale_targets_cache{$path} = time();
                                print $OUT "[auto-rescan] $path $op detected\n";
                            }
                        }
                    }
                }

                # Check if STDIN has input
                if (vec($rout, fileno(STDIN), 1)) {
                    # Input available - read it directly from STDIN
                    print $OUT $prompt if ($echo && $is_tty);
                    $input = <STDIN>;
                    unless (defined $input) {
                        # EOF (Ctrl-D) or Ctrl-C
                        if ($SmakCli::cancel_requested) {
                            $SmakCli::cancel_requested = 0;  # Clear the flag
                            next;  # Return to prompt, don't exit
                        }
                        last;  # Ctrl-D or other termination
                    }
                }
            } elsif ($nfound == 0) {
                # Timeout - no activity
                next;  # Continue loop
            } else {
                # Error in select
                last;
            }
        }
        $have_input = 0;  # Only use provided input once

        chomp $input;

        # Skip comment lines (but not empty lines, those are handled below)
        next if $input =~ /^\s*#/;

        # Echo the line if echo mode is enabled (only in TTY mode)
        if ($echo && $input ne '' && $is_tty) {
            print "$prompt$input\n";
        }

        # Skip empty input
        next if $input =~ /^\s*$/;

        # Add to history
        $term->addhistory($input) if $input =~ /\S/;

        # Parse command
        my @parts = split /\s+/, $input;
        my $cmd = lc($parts[0]);

        if ($cmd eq 'quit' || $cmd eq 'q' || $cmd eq 'exit') {
            last;
        }
        elsif ($cmd eq 'help' || $cmd eq 'h' || $cmd eq '?') {
            print $OUT <<'HELP';
Commands:
  list, l              - List all rules
  rules <target>       - Show rules for a specific target
  show <target>        - Alias for 'rules <target>'
  build <target>       - Build a target
  progress	       - Show work in progress
  rescan               - Rescan timestamps
  rescan -auto         - Enable auto-rescan (detects file changes automatically)
  rescan -noauto       - Disable auto-rescan
  vpath <file>         - Test vpath resolution for a file
  dry-run <target>     - Dry run a target
  print <expr>         - Evaluate and print an expression (in isolated subprocess)
  eval <expr>          - Evaluate a Perl expression
  safe-eval <expr>     - Evaluate a Perl expression (in isolated subprocess)
  !<command>           - Run a shell command
  set                  - Show control variables
  set <var> <value>    - Set a control variable (timeout, prompt, echo)
  add-rule <target> : <deps> : <rule>
                       - Add a new rule
  mod-rule <target> : <rule>
                       - Modify rule commands
  mod-deps <target> : <deps>
                       - Modify dependencies
  del-rule <target>    - Delete a rule
  save <file>          - Save modifications to file
  help, h, ?           - Show this help
  quit, q, exit        - Exit debugger
HELP
        }
        elsif ($cmd eq 'list' || $cmd eq 'l') {
            print_rules();
        }
        elsif ($cmd eq 'rules' || $cmd eq 'show') {
            if (@parts < 2) {
                print $OUT "Usage: rules <target>\n";
            } else {
                my $target = $parts[1];

                # Look for explicit fixed rules
                my $found = 0;
                for my $key (keys %fixed_deps) {
                    if ($key =~ /^([^\t]+)\t\Q$target\E$/) {
                        my $mf = $1;
                        $found = 1;
                        print $OUT "Explicit rule in $mf:\n";
                        print $OUT "  Target: $target\n";

                        # Show dependencies
                        if (exists $fixed_deps{$key}) {
                            my @deps = @{$fixed_deps{$key}};
                            # Convert $MV{VAR} back to $(VAR) for display
                            my @display_deps = map {
                                my $d = $_;
                                $d =~ s/\$MV\{([^}]+)\}/\$($1)/g;
                                $d;
                            } @deps;
                            print $OUT "  Dependencies: " . join(' ', @display_deps) . "\n";
                        }

                        # Show order-only prerequisites if any
                        if (exists $fixed_order_only{$key}) {
                            my @order_only = @{$fixed_order_only{$key}};
                            my @display_order = map {
                                my $d = $_;
                                $d =~ s/\$MV\{([^}]+)\}/\$($1)/g;
                                $d;
                            } @order_only;
                            print $OUT "  Order-only prerequisites: " . join(' ', @display_order) . "\n";
                        }

                        # Show commands
                        my $rule = $fixed_rule{$key} || '';
                        if ($rule && $rule =~ /\S/) {
                            # Convert $MV{VAR} back to $(VAR) for display
                            $rule =~ s/\$MV\{([^}]+)\}/\$($1)/g;
                            print $OUT "  Commands:\n";
                            for my $line (split /\n/, $rule) {
                                print $OUT "  $line\n";
                            }
                        } else {
                            print $OUT "  Commands: (none)\n";
                        }
                    }
                }

                # Check for pattern rules that might match
                for my $key (keys %pattern_rule) {
                    if ($key =~ /^([^\t]+)\t(.+)$/) {
                        my ($mf, $pattern) = ($1, $2);
                        my $pattern_re = quotemeta($pattern);
                        $pattern_re =~ s/\\%/(.*)/;
                        $pattern_re = "^$pattern_re\$";

                        if ($target =~ /$pattern_re/) {
                            my $stem = $1 // '';
                            print $OUT "Pattern rule in $mf:\n";
                            print $OUT "  Pattern: $pattern\n";
                            print $OUT "  Matches: $target (stem='$stem')\n";

                            if (exists $pattern_deps{$key}) {
                                my @deps = @{$pattern_deps{$key}};
                                my @display_deps = map {
                                    my $d = $_;
                                    $d =~ s/\$MV\{([^}]+)\}/\$($1)/g;
                                    $d =~ s/%/$stem/g;
                                    $d;
                                } @deps;
                                print $OUT "  Prereqs pattern: " . join(' ', @{$pattern_deps{$key}}) . "\n";
                                print $OUT "  Expanded prereqs: " . join(' ', @display_deps) . "\n";
                            }

                            my $rule = $pattern_rule{$key} || '';
                            if ($rule && $rule =~ /\S/) {
                                $rule =~ s/\$MV\{([^}]+)\}/\$($1)/g;
                                print $OUT "  Commands:\n";
                                for my $line (split /\n/, $rule) {
                                    print $OUT "  $line\n";
                                }
                            }
                            $found = 1;
                        }
                    }
                }

                if (!$found) {
                    print $OUT "No rules found for target '$target'\n";
                    print $OUT "Target may be built by implicit rules or already exists\n";
                }
            }
        }
        elsif ($cmd eq 'build') {
            if (@parts < 2) {
                print $OUT "Usage: build <target>\n";
            } else {
                my $target = $parts[1];

                # Check if we have a job server connection
                if ($job_server_socket) {
                    # Using job server - submit directly and wait for completion
                    my $build_start_time = time();

                    # Submit the job directly to job server (avoid race condition with build_target)
                    use IO::Select;
                    use Cwd 'getcwd';
                    my $cwd = getcwd();

                    print $job_server_socket "SUBMIT_JOB\n";
                    print $job_server_socket "$target\n";
                    print $job_server_socket "$cwd\n";
                    print $job_server_socket "true\n";  # Composite target placeholder command
                    $job_server_socket->flush();

                    # Wait for job completion, displaying output as it arrives
                    my $select = IO::Select->new($job_server_socket);
                    my $job_done = 0;
                    my $cancelled = 0;
                    my $timeout = 60;  # 60 seconds total timeout
                    my $deadline = time() + $timeout;

                    while (!$job_done && !$cancelled && time() < $deadline) {
                        # Check for Ctrl-C cancel request
                        if ($SmakCli::cancel_requested) {
                            print $OUT "\nCtrl-C - Cancelling build...\n";
                            print $job_server_socket "KILL_WORKERS\n";
                            $job_server_socket->flush();
                            $SmakCli::cancel_requested = 0;
                            $cancelled = 1;
                            # Drain socket to clear pending messages
                            while ($select->can_read(0.5)) {
                                my $drain = <$job_server_socket>;
                                last unless defined $drain;
                            }
                            last;
                        }
                        # Process messages from job server
                        if ($select->can_read(0.1)) {
                            my $response = <$job_server_socket>;
                            unless (defined $response) {
                                print $OUT "Connection to job server lost\n";
                                $job_done = 1;   # not "timed out": it is gone
                                last;
                            }
                            chomp $response;

                            if ($response =~ /^OUTPUT (.*)$/) {
                                print $OUT "$1\n";
                                $OUT->flush() if $OUT->can('flush');
                            } elsif ($response =~ /^ERROR (.*)$/) {
                                print $OUT "ERROR: $1\n";
                                $OUT->flush() if $OUT->can('flush');
                            } elsif ($response =~ /^WARN (.*)$/) {
                                print $OUT "WARN: $1\n";
                                $OUT->flush() if $OUT->can('flush');
                            } elsif ($response =~ /^JOB_COMPLETE\s+(\S+)\s+(\d+)$/) {
                                my ($completed_target, $exit_code) = ($1, $2);
                                # Only stop when we get completion for our requested target
                                if ($completed_target eq $target) {
                                    $job_done = 1;
                                    my $elapsed = time() - $build_start_time;
                                    if ($exit_code != 0) {
                                        # Failure message already shown via ERROR/OUTPUT
                                    }
                                }
                            }
                        }
                    }

                    if (!$job_done && !$cancelled) {
                        print $OUT "Build timed out after ${timeout}s\n";
                    }
                } else {
                    # No job server - build sequentially
                    eval { build_target($target); };
                    if ($@) {
                        print $OUT "Error building target: $@\n";
                    }
                }
            }
        }
        elsif ($cmd eq 'progress') {
	    foreach my $target (keys %in_progress) {
		my $state = $in_progress{$target};
		my $op = lc($parts[1]);
		print STDERR "$target\n$state\n";
		if ('done' eq $state && 'clear' eq $op) {
		    undef $in_progress{$target};
		}
	    }
	}
        elsif ($cmd eq 'rescan') {
            # Handle rescan command
            shift @parts;  # Remove 'rescan' from @parts to get just the arguments
            my $arg = @parts > 0 ? $parts[0] : '';

            if ($arg eq '-auto') {
                # Enable auto-rescan with background watcher
                if (!$watcher_pid) {
                    # Create socketpair for bidirectional communication
                    use Socket;
                    socketpair(my $parent_sock, my $child_sock, AF_UNIX, SOCK_STREAM, PF_UNSPEC)
                        or die "socketpair failed: $!";

                    $parent_sock->autoflush(1);
                    $child_sock->autoflush(1);

                    $watcher_pid = fork();
                    die "fork failed: $!" unless defined $watcher_pid;

                    if ($watcher_pid == 0) {
                        # Child process - run watcher
                        close($parent_sock);
                        auto_rescan_watcher($child_sock, \$makefile);
                        exit 0;  # Should never reach here
                    } else {
                        # Parent process - keep parent socket
                        close($child_sock);
                        $watcher_socket = $parent_sock;
                        $auto_rescan_enabled = 1;
                        print $OUT "Auto-rescan enabled (background watcher PID $watcher_pid)\n";
                    }
                } else {
                    print $OUT "Auto-rescan already enabled (PID $watcher_pid)\n";
                }

            } elsif ($arg eq '-noauto') {
                # Disable auto-rescan and shutdown watcher
                if ($watcher_pid) {
                    print $watcher_socket "SHUTDOWN\n" if $watcher_socket;
                    waitpid($watcher_pid, 0);
                    close($watcher_socket) if $watcher_socket;
                    $watcher_pid = undef;
                    $watcher_socket = undef;
                }
                $auto_rescan_enabled = 0;
                print $OUT "Auto-rescan disabled.\n";

            } else {
                # One-time rescan
                if ($job_server_socket) {
                    cmd_rescan(\@parts, $job_server_socket, undef);
                } else {
                    # Perform immediate scan
                    my %temp_mtimes;
                    my $stale_count = perform_auto_rescan(\%temp_mtimes, $OUT);
                    print $OUT "Rescan complete. Marked $stale_count target(s) as stale.\n";
                }
            }
        }
        elsif ($cmd eq 'vpath') {
            if (@parts < 2) {
                print $OUT "Usage: vpath <file>\n";
            } else {
                my $file = $parts[1];
                use Cwd 'getcwd';
                my $cwd = getcwd();

                # Show vpath patterns
                print $OUT "Available vpath patterns:\n";
                if (keys %vpath) {
                    for my $p (keys %vpath) {
                        print $OUT "  '$p' => [" . join(", ", @{$vpath{$p}}) . "]\n";
                    }
                } else {
                    print $OUT "  (none)\n";
                }

                # Test resolution
                print $OUT "\nResolving '$file':\n";
                my $resolved = resolve_vpath($file, $cwd);
                if ($resolved ne $file) {
                    print $OUT "  ✓ Resolved to: $resolved\n";
                } else {
                    print $OUT "  ✗ Not resolved (returned as-is)\n";
                }
            }
        }
        elsif ($cmd eq 'dry-run') {
            if (@parts < 2) {
                print $OUT "Usage: dry-run <target>\n";
            } else {
                my $target = $parts[1];
                local $dry_run_mode = 1;
                build_target($target);
            }
        }
        elsif ($cmd eq 'print') {
            my $expr = $input;
            $expr =~ s/^\s*print\s+//;

	    $SmakCli::cli_owner = $$;

            # Fork a subprocess to evaluate the expression with a timeout
            my $pid = fork();
            if (!defined $pid) {
                print $OUT "Failed to fork: $!\n";
                next;
            }

            if ($pid == 0) {
                # Child process
                # Expand variables in the expression
                my $expanded = expand_vars($expr);
                print "$expanded\n";
                exit 0;
            } else {
                # Parent process
                my $start_time = time();
                my $timed_out = 0;

                while (1) {
                    my $kid = waitpid($pid, WNOHANG);
                    if ($kid > 0) {
                        # Child exited
                        last;
                    }
                    if (time() - $start_time > $timeout) {
                        # Timeout
                        kill 'KILL', $pid;
                        waitpid($pid, 0);
                        $timed_out = 1;
                        last;
                    }
                    select(undef, undef, undef, 0.1);  # Sleep 0.1 seconds
                }

                if ($timed_out) {
                    print $OUT "Evaluation timed out after $timeout seconds\n";
                }
            }
        }
        elsif ($cmd eq 'set') {
            if (@parts == 1) {
                print $OUT "Control variables:\n";
                print $OUT "  timeout = $timeout\n";
                print $OUT "  prompt = $prompt\n";
                print $OUT "  echo = $echo\n";
            } elsif (@parts >= 3) {
                my $var = lc($parts[1]);
                my $value = join(' ', @parts[2..$#parts]);

                if ($var eq 'timeout') {
                    $timeout = $value;
                    print $OUT "Set timeout = $timeout\n";
                } elsif ($var eq 'prompt') {
                    # Remove quotes if present
                    $value =~ s/^["']|["']$//g;
                    $prompt = $value;
                    print $OUT "Set prompt = $prompt\n";
                } elsif ($var eq 'echo') {
                    $echo = $value;
                    print $OUT "Set echo = $echo\n";
                } else {
                    print $OUT "Unknown variable: $var\n";
                }
            } else {
                print $OUT "Usage: set <variable> <value>\n";
            }
        }
        elsif ($cmd eq 'add-rule') {
            if ($input =~ /^\s*add-rule\s+(.+?)\s*:\s*(.+?)\s*:\s*(.+)$/i) {
                my ($target, $deps, $rule_text) = ($1, $2, $3);

                # Handle escape sequences
                $rule_text =~ s/\\n/\n/g;
                $rule_text =~ s/\\t/\t/g;

                # Ensure each line starts with a tab
                $rule_text = join("\n", map { /^\t/ ? $_ : "\t$_" } split(/\n/, $rule_text));

                add_rule($target, $deps, $rule_text);
            } else {
                print $OUT "Usage: add-rule <target> : <deps> : <rule>\n";
            }
        }
        elsif ($cmd eq 'mod-rule') {
            if ($input =~ /^\s*mod-rule\s+(.+?)\s*:\s*(.+)$/i) {
                my ($target, $rule_text) = ($1, $2);

                # Handle escape sequences
                $rule_text =~ s/\\n/\n/g;
                $rule_text =~ s/\\t/\t/g;

                # Ensure each line starts with a tab
                $rule_text = join("\n", map { /^\t/ ? $_ : "\t$_" } split(/\n/, $rule_text));

                modify_rule($target, $rule_text);
            } else {
                print $OUT "Usage: mod-rule <target> : <rule>\n";
            }
        }
        elsif ($cmd eq 'mod-deps') {
            if ($input =~ /^\s*mod-deps\s+(.+?)\s*:\s*(.+)$/i) {
                my ($target, $deps) = ($1, $2);
                modify_deps($target, $deps);
            } else {
                print $OUT "Usage: mod-deps <target> : <deps>\n";
            }
        }
        elsif ($cmd eq 'del-rule') {
            if (@parts >= 2) {
                my $target = $parts[1];
                delete_rule($target);
            } else {
                print $OUT "Usage: del-rule <target>\n";
            }
        }
        elsif ($cmd eq 'save') {
            if (@parts >= 2) {
                my $filename = $parts[1];
                save_modifications($filename);
            } else {
                print $OUT "Usage: save <filename>\n";
            }
        }
        elsif ($cmd eq 'eval') {
           my $expr = $input;
           $expr =~ s/^\s*eval\s+//;
	   my $result = eval $expr;
	   if ($@) {
	       print "Error: $@\n";
	   } else {
	       print "$result\n" if defined $result;
	   }
	}
        elsif ($cmd eq 'safe-eval') {
            my $expr = $input;
            $expr =~ s/^\s*eval\s+//;

            # Evaluate Perl expression in subprocess with timeout
            my $pid = fork();
            if (!defined $pid) {
                print $OUT "Failed to fork: $!\n";
                next;
            }

            if ($pid == 0) {
                # Child process - evaluate the expression
                my $result = eval $expr;
                if ($@) {
                    print "Error: $@\n";
                } else {
                    print "$result\n" if defined $result;
                }
                exit 0;
            } else {
                # Parent process - wait with timeout
                my $start_time = time();
                my $timed_out = 0;

                while (1) {
                    my $kid = waitpid($pid, WNOHANG);
                    if ($kid > 0) {
                        last;
                    }
                    if (time() - $start_time > $timeout) {
                        kill 'KILL', $pid;
                        waitpid($pid, 0);
                        $timed_out = 1;
                        last;
                    }
                    select(undef, undef, undef, 0.1);
                }

                if ($timed_out) {
                    print $OUT "Evaluation timed out after $timeout seconds\n";
                }
            }
        }
        elsif ($input =~ /^!(.+)/) {
            # Shell command execution
            my $shell_cmd = $1;
            system($shell_cmd);
        }
        else {
            print $OUT "Unknown command: $cmd (type 'help' for commands)\n";
        }

	last if $exit_after_one;
    }

    # Cleanup: shutdown watcher process if running
    if ($watcher_pid) {
        print $watcher_socket "SHUTDOWN\n" if $watcher_socket;
        waitpid($watcher_pid, 0);
        close($watcher_socket) if $watcher_socket;
    }
}

sub print_rules {
    print "Rules parsed from $makefile:\n";
    print "=" x 60 . "\n\n";

    # Print pseudo rules
    if (keys %pseudo_rule || keys %pseudo_deps) {
        print "PSEUDO RULES (.PHONY, .PRECIOUS, etc.):\n";
        print "-" x 60 . "\n";
        my %seen;
        for my $key (sort keys %pseudo_rule, keys %pseudo_deps) {
            next if $seen{$key}++;
            print "Key: $key\n";
            print "Dependencies: ", join(', ', @{$pseudo_deps{$key} || []}), "\n";
            print "Rule:\n", format_output($pseudo_rule{$key} || "(none)\n");
            print "-" x 60 . "\n";
        }
        print "\n";
    }

    # Print pattern rules
    if (keys %pattern_rule || keys %pattern_deps) {
        print "PATTERN RULES (with % wildcards):\n";
        print "-" x 60 . "\n";
        my %seen;
        for my $key (sort keys %pattern_rule, keys %pattern_deps) {
            next if $seen{$key}++;
            print "Key: $key\n";
            print "Dependencies: ", join(', ', @{$pattern_deps{$key} || []}), "\n";
            print "Rule:\n", format_output($pattern_rule{$key} || "(none)\n");
            print "-" x 60 . "\n";
        }
        print "\n";
    }

    # Print fixed rules
    if (keys %fixed_rule || keys %fixed_deps) {
        print "FIXED RULES:\n";
        print "-" x 60 . "\n";
        my %seen;
        for my $key (sort keys %fixed_rule, keys %fixed_deps) {
            next if $seen{$key}++;
            print "Key: $key\n";
            print "Dependencies: ", join(', ', @{$fixed_deps{$key} || []}), "\n";
            print "Rule:\n", format_output($fixed_rule{$key} || "(none)\n");
            print "-" x 60 . "\n";
        }
        print "\n";
    }

    # Print variables
    if (keys %MV) {
        print "VARIABLES:\n";
        print "-" x 60 . "\n";
        for my $var (sort keys %MV) {
            my $value = format_output($MV{$var});
            print "$var = $value\n";
        }
    }
}

# List all targets, optionally filtered by pattern
sub list_targets {
    my ($pattern) = @_;
    $pattern ||= '';

    my %targets;

    # Collect from fixed rules and deps
    # Key format is: base\ttarget
    for my $key (keys %fixed_rule) {
        my ($base, $target) = split(/\t/, $key);
        $targets{$target} = 1;
    }
    for my $key (keys %fixed_deps) {
        my ($base, $target) = split(/\t/, $key);
        $targets{$target} = 1;
    }

    # Collect from pattern rules and deps
    for my $key (keys %pattern_rule) {
        my ($base, $target) = split(/\t/, $key);
        $targets{$target} = 1;
    }
    for my $key (keys %pattern_deps) {
        my ($base, $target) = split(/\t/, $key);
        $targets{$target} = 1;
    }

    # Collect from pseudo rules and deps
    for my $key (keys %pseudo_rule) {
        my ($base, $target) = split(/\t/, $key);
        $targets{$target} = 1;
    }
    for my $key (keys %pseudo_deps) {
        my ($base, $target) = split(/\t/, $key);
        $targets{$target} = 1;
    }

    # Filter by pattern if provided
    my @result;
    if ($pattern) {
        @result = grep { /$pattern/ } keys %targets;
    } else {
        @result = keys %targets;
    }

    return @result;
}

# List all variables, optionally filtered by pattern
sub list_variables {
    my ($pattern) = @_;
    $pattern ||= '';

    my @result;
    if ($pattern) {
        @result = grep { /$pattern/ } keys %MV;
    } else {
        @result = keys %MV;
    }

    return @result;
}

# Get variable value (expanded)
sub get_variable {
    my ($var) = @_;

    # Check command-line overrides first
    return expand_vars($cmd_vars{$var}) if exists $cmd_vars{$var};

    # Check makefile variables
    return expand_vars($MV{$var}) if exists $MV{$var};

    # Check environment
    return $ENV{$var} if exists $ENV{$var};

    return '';
}

sub detect_fuse_monitor {
    my ($path) = @_;
    # Check if we're in a FUSE filesystem

    my $mountpoint;
    my $port;
    my $server;
    my $remote_path;
    
    # Use df to get the mountpoint for current directory
    my $df_output = `df $path 2>/dev/null | tail -1`;
    if ($df_output =~ /\s+(\/\S+)$/) {
	$mountpoint = $1;
	vprint "Mount point for current directory: $mountpoint\n";
    } else {
	return ();
    }
    
    # Read /proc/mounts to verify it's a FUSE filesystem
    open(my $mounts, '<', '/proc/mounts') or return ();
    my $is_fuse = 0;
    my $fstype;
    while (my $line = <$mounts>) {
	# Look for fuse.sshfs or similar at our mountpoint
	if ($line =~ /^(\S+)\s+\Q$mountpoint\E\s+fuse\.(\S+)/) {
	    my $remote = $1;
	    $fstype = $2;
	    $remote =~ /((.*)@)(.*):(.*)/;
	    $remote_path = $4;
	    $server = $3;
	    $is_fuse = 1;
	    vprint "Detected FUSE filesystem: $fstype at $mountpoint\n";
	    last;
	}
    }
    close($mounts);
    
    return () unless $is_fuse;
    
    # Find the FUSE monitor port using lsof -i
    # Look for sshfs processes with LISTEN state
    my $lsof_output = `lsof -i 2>/dev/null | grep sshfs | grep LISTEN`;
    for my $line (split /\n/, $lsof_output) {
	# Parse lsof output: sshfs PID user ... TCP *:PORT (LISTEN)
	if ($line =~ /sshfs\s+(\d+)\s+.*TCP\s+\*:(\d+)\s+\(LISTEN\)/) {
	    my ($pid, $port) = ($1, $2);
	    vprint "Found FUSE monitor on port $port (PID $pid)\n";
	    return ($mountpoint, $port, $server, $remote_path);
	}
    }
    
    return ();
}

# Get FUSE remote server information from df output
# Returns (server, remote_path) or (undef, undef) if not FUSE
sub get_fuse_remote_info {
    my ($path) = @_;
    $path //= '.';

    my ($mountpoint, $port, $server, $remote_path) = detect_fuse_monitor($path);

    return ($server, $remote_path);
}

# Show dependencies for a target
sub show_dependencies {
    my ($target) = @_;

    # Try different rule types
    my $found = 0;

    # Check fixed rules
    # Key format is: base\ttarget
    for my $key (keys %fixed_deps) {
        my ($base, $t) = split(/\t/, $key);
        if ($t eq $target) {
            print "Target: $target (fixed rule)\n";
            print "Base directory: $base\n";
            my @deps = @{$fixed_deps{$key} || []};
            my @active_deps = grep { !is_ignored_dir($_) } @deps;
            my @ignored_deps = grep { is_ignored_dir($_) } @deps;

            if (@active_deps) {
                print "Dependencies:\n";
                foreach my $dep (@active_deps) {
                    print "  $dep\n";
                }
            } else {
                print "No dependencies\n";
            }

            if (@ignored_deps) {
                print "Ignored dependencies (" . scalar(@ignored_deps) . " in system directories):\n";
                foreach my $dep (@ignored_deps[0..9]) {
                    last unless defined $dep;
                    print "  $dep\n";
                }
                if (@ignored_deps > 10) {
                    print "  ... (" . (@ignored_deps - 10) . " more)\n";
                }
            }
            if (exists $fixed_rule{$key}) {
                print "Rule:\n";
                my @lines = split(/\n/, $fixed_rule{$key});
                foreach my $line (@lines) {
                    print "  $line\n";
                }
            }
            $found = 1;
            print "\n";
        }
    }

    # Check pattern rules
    for my $key (keys %pattern_deps) {
        my ($base, $t) = split(/\t/, $key);
        if ($t eq $target) {
            print "Target: $target (pattern rule)\n";
            print "Base directory: $base\n";
            my @deps = @{$pattern_deps{$key} || []};
            if (@deps) {
                print "Dependencies:\n";
                foreach my $dep (@deps) {
                    print "  $dep\n";
                }
            } else {
                print "No dependencies\n";
            }
            if (exists $pattern_rule{$key}) {
                print "Rule:\n";
                my @lines = split(/\n/, $pattern_rule{$key});
                foreach my $line (@lines) {
                    print "  $line\n";
                }
            }
            $found = 1;
            print "\n";
        }
    }

    # Check pseudo rules
    for my $key (keys %pseudo_deps) {
        my ($base, $t) = split(/\t/, $key);
        if ($t eq $target) {
            print "Target: $target (phony/pseudo)\n";
            print "Base directory: $base\n";
            my @deps = @{$pseudo_deps{$key} || []};
            if (@deps) {
                print "Dependencies:\n";
                foreach my $dep (@deps) {
                    print "  $dep\n";
                }
            } else {
                print "No dependencies\n";
            }
            if (exists $pseudo_rule{$key}) {
                print "Rule:\n";
                my @lines = split(/\n/, $pseudo_rule{$key});
                foreach my $line (@lines) {
                    print "  $line\n";
                }
            }
            $found = 1;
            print "\n";
        }
    }

    unless ($found) {
        print "No rule found for target: $target\n";
    }
}

# Job-master main loop - runs in forked child with full Makefile data
# This allows intelligent dependency-aware parallelization
# Scheduler state for SIGUSR1: queued jobs with each dependency's status,
# running jobs, relays and their outstanding targets.
sub dump_job_master_state {
    my ($file) = @_;
    our (@job_queue, %running_jobs, %child_job_targets, %child_all_submitted,
         %completed_targets, %failed_targets, %pending_composite, %deferred_deps, @child_sockets);
    open(my $fh, '>', $file) or return;
    my $st = sub {
        my $d = shift;
        return 'done' if $completed_targets{$d};
        return "failed($failed_targets{$d})" if exists $failed_targets{$d};
        my $ip = $in_progress{$d};
        return defined $ip ? "in_progress=" . (ref $ip ? 'worker' : $ip) : (-e $d ? 'exists' : 'missing');
    };
    printf $fh "time %s\nqueued %d, running %d, relays %d\n\n", scalar(localtime), scalar(@job_queue),
        scalar(keys %running_jobs), scalar(@child_sockets);
    print $fh "RUNNING\n";
    for my $id (sort { $a <=> $b } keys %running_jobs) {
        my $r = $running_jobs{$id};
        (my $c = $r->{command} // '') =~ s/\n/ ; /g;
        printf $fh "  #%s %s  [%s]\n", $id, $r->{target}, substr($c, 0, 160);
    }
    print $fh "\nQUEUED\n";
    for my $j (@job_queue) {
        printf $fh "  %s layer=%s%s%s\n", $j->{target}, $j->{layer} // '?',
            ($j->{from_child} ? ' relay' . ($j->{child_ready} ? '' : '(not ready)') : ''),
            ($deferred_deps{$j->{target}} ? " deferred-on=$deferred_deps{$j->{target}}{dep}" : '');
        printf $fh "      dep %s: %s\n", $_, $st->($_) for @{$j->{deps} || []};
    }
    print $fh "\nRELAYS\n";
    for my $sock (@child_sockets) {
        my @left = sort keys %{$child_job_targets{$sock} || {}};
        printf $fh "  %s submitted=%s outstanding=%d\n", $sock, ($child_all_submitted{$sock} ? 'all' : 'partial'), scalar(@left);
        printf $fh "      %s: %s\n", $_, $st->($_) for @left[0 .. ($#left < 20 ? $#left : 19)];
    }
    print $fh "\nPENDING COMPOSITES\n";
    for my $c (sort keys %pending_composite) {
        printf $fh "  %s waits for: %s\n", $c, join(' ', map { "$_(" . $st->($_) . ")" } @{$pending_composite{$c}{deps} || []});
    }
    close($fh);
}

sub run_job_master {
    my ($num_workers, $arg_bin_dir) = @_;
    our $bin_dir = $arg_bin_dir;
    my $base_workers = $num_workers;   # -jN, for sub-make slot accounting
    my $extra_workers = 0;             # spawned for blocked sub-makes

    use IO::Socket::INET;
    use IO::Select;
    use POSIX qw(:sys_wait_h);
    use Cwd qw(abs_path getcwd);

    # Set project root to current directory at job-master startup
    # All target paths will be computed relative to this
    $project_root = getcwd();

    # Mark that we're inside the job server — execute_builtin uses this to
    # return undef for recursive make commands so they fall through to the
    # async parallel fork mechanism in dispatch_jobs
    $in_job_server = 1;

    # Job-master should ignore SIGINT (Ctrl-C)
    # The CLI process handles cancellation - job-master should keep running
    $SIG{INT} = 'IGNORE';

    # SIGHUP tells the job-server to detach from any connected CLI client
    # Useful when the CLI is remote and hard to locate
    my $hup_received = 0;
    my $explicitly_detached = 0;  # Set when detached via SIGHUP or detach command
    $SIG{HUP} = sub { $hup_received = 1; };
    # kill -USR1 <smak-server>: write the scheduler state to
    # /tmp/smak-jobmaster-<pid>.state (for diagnosing a stalled build)
    $SIG{USR1} = sub { dump_job_master_state("/tmp/smak-jobmaster-$$.state") };

    # Job-master has access to all parsed Makefile data:
    # Bring package-level variables into scope
    our %fixed_deps;
    our %pattern_deps;
    our %pseudo_deps;
    our %fixed_rule;
    our %pattern_rule;
    our %pseudo_rule;
    our %MV;  # Variables
    our $makefile;  # Current makefile path
    our %rules;  # All rules (for is_build_relevant and stale checking)
    our %targets;  # All targets
    our $ssh_host;  # SSH host for remote workers (legacy single-host)
    our @ssh_hosts;  # Multi-host: [{host, count, mount}, ...]
    our $remote_cd;  # Remote directory for SSH workers

    our @workers;
    our %worker_status;  # socket => {ready => 0/1, task_id => N}

    # Single worker script for both normal and dry-run modes
    # Dry-run is signaled per-job via EXTERNAL_CMDS_DRY protocol message
    my $worker_script = "$bin_dir/smak-worker";
    warn "DEBUG: dry_run_mode=$dry_run_mode, worker_script=$worker_script\n" if $ENV{SMAK_DEBUG};
    die "Worker script not found: $worker_script\n" unless -x $worker_script;

    if (@ssh_hosts) {
        vprint "SSH mode: distributed remote workers\n";
        for my $rh (@ssh_hosts) {
            vprint "  $rh->{host}: $rh->{count} worker(s)\n";
        }
    } elsif ($ssh_host) {
        vprint "SSH mode: all workers on $ssh_host via reverse port forwarding\n";
    }

    # Create socket server for master connections
    # Use 'our' instead of 'my' to avoid "will not stay shared" warnings
    # from named subs (dispatch_jobs, check_and_send_idle, etc.) that reference these
    our $master_server = IO::Socket::INET->new(
        LocalAddr => '127.0.0.1',
        LocalPort => 0,  # Let OS assign port
        Proto     => 'tcp',
        Listen    => 64,  # Handle burst of parallel recursive make connections
        Reuse     => 1,
    ) or die "Cannot create master server: $!\n";

    my $master_port = $master_server->sockport();
    vprint "Job-master master server on port $master_port\n";

    # Export SMAK_JOB_SERVER in the job-server's own environment so that ALL
    # child processes (builtin forks, worker exec'd commands) automatically
    # inherit it.  This replaces per-fork propagation via worker_env (Gotcha #7).
    $ENV{SMAK_JOB_SERVER} = "127.0.0.1:$master_port";

    # Create socket server for workers
    # SMAK_WORKER_BIND / SMAK_WORKER_PORT: LAN-facing worker listener so
    # remote workers (e.g. --ssh hosts without tunnels) can dial in directly.
    our $worker_server = IO::Socket::INET->new(
        LocalAddr => $ENV{SMAK_WORKER_BIND} || '127.0.0.1',
        LocalPort => $ENV{SMAK_WORKER_PORT} || 0,
        Proto     => 'tcp',
        Listen    => $num_workers,
        Reuse     => 1,
    ) or die "Cannot create worker server: $!\n";

    my $worker_port = $worker_server->sockport();
    vprint "Job-master worker server on port $worker_port\n";

    # Create socket server for observers (monitoring/attach)
    our $observer_server = IO::Socket::INET->new(
        LocalAddr => '127.0.0.1',
        LocalPort => 0,  # Let OS assign port
        Proto     => 'tcp',
        Listen    => 5,  # Allow multiple observers
        Reuse     => 1,
    ) or die "Cannot create observer server: $!\n";

    my $observer_port = $observer_server->sockport();
    vprint "Job-master observer server on port $observer_port\n";

    # Write ports to file for smak-attach to find
    my $port_dir = get_port_file_dir();
    my $port_file = "$port_dir/smak-jobserver-$$.port";
    # Write then rename: start_job_server polls for the file and must never
    # see it empty or half-written (the "Cannot connect to job-master:
    # Connection refused" startup race).
    open(my $port_fh, '>', "$port_file.tmp") or warn "Cannot write port file: $!\n";
    if ($port_fh) {
        print $port_fh "$observer_port\n";
        print $port_fh "$master_port\n";
        print $port_fh "token $Smak::port_token\n" if defined $Smak::port_token;
        # The smak that started (and so is using) this server; kill_old_js
        # leaves it alone while that process runs
        print $port_fh "owner " . getppid() . "\n";
        close($port_fh);
        rename("$port_file.tmp", $port_file) or warn "Cannot rename port file: $!\n";

        # Create symlink in current directory for easy access
        my $local_link = ".smak.connect";
        unlink($local_link) if -l $local_link;  # Remove old symlink if exists
        if (!symlink($port_file, $local_link)) {
            warn "Warning: Cannot create symlink $local_link: $!\n" if $ENV{SMAK_DEBUG};
        }
    }

    our @observers;  # List of connected observers

    # Detect and connect to FUSE filesystem monitor
    my $fuse_socket;
    my %inode_cache;  # inode => path
    my %pending_path_requests;  # inode => 1 (waiting for resolution)
    my %file_modifications;  # path => {workers => [pids], last_op => time}
    our %dirty_files;  # Manually marked dirty files: path => 1 (global for cmd_dirty)
    my $watch_client;  # Client socket to send watch notifications to

    our %worker_env;

    # Helper to check if a file path is relevant to the build
    sub is_build_relevant {
        my ($path) = @_;

        # In debug mode, show everything
        return 1 if $ENV{SMAK_DEBUG};

        # Skip .git files and directories
        return 0 if $path =~ /\/\.git\//;
        return 0 if $path =~ /\.git$/;

        # Skip lock files and temp files
        return 0 if $path =~ /\.lock$/;
        return 0 if $path =~ /~$/;
        return 0 if $path =~ /\.tmp$/;
        return 0 if $path =~ /\.swp$/;

        # Get just the filename (might be absolute path)
        my $file = $path;
        $file =~ s{^.*/}{};  # Remove directory path

        # Check if it's a known target or has a rule
        return 1 if exists $rules{$file};
        return 1 if exists $targets{$file};

        # Check if it matches any pattern in rules (for wildcards)
        for my $rule_pattern (keys %rules) {
            if ($file =~ /$rule_pattern/) {
                return 1;
            }
        }

        # Check common source file extensions
        return 1 if $path =~ /\.(c|cc|cpp|cxx|C|h|hpp|hxx|H)$/;
        return 1 if $path =~ /\.(f|f90|f95|F|F90|F95)$/;
        return 1 if $path =~ /\.(s|S|asm)$/;
        return 1 if $path =~ /\.(java|py|pl|pm|rb)$/;
        return 1 if $path =~ /\.(o|a|so|dylib|dll)$/;

        # Default to not showing
        return 0;
    }

    sub send_env {
	my ($worker) = @_;
	
	print $worker "ENV_START\n";
	for my $key (keys %worker_env) {
	    print $worker "ENV $key=$worker_env{$key}\n";
	}
	print $worker "ENV_END\n";
    }

    # A relaying sub-make's "Leaving directory" (CHILD_LAST_OUTPUT), by socket
    our %child_last_output;
    sub child_last_output {
        our $master_socket;
        my ($sock) = @_;
        my $text = delete $child_last_output{$sock};
        return unless defined $text;
        if ($master_socket) { print $master_socket "OUTPUT $text\n"; $master_socket->flush(); }
        else { print "$text\n"; STDOUT->flush(); }
    }
    # What a relaying sub-make sent of its environment (CHILD_ENV), by socket
    our %child_env;

    # The environment of that sub-make's jobs where it differs from the
    # workers': name => value (undef: not set), or undef if it is the same.
    sub child_job_env {
        my ($socket) = @_;
        my $sent = $child_env{$socket} or return undef;
        my %env;
        for my $name (keys %$sent) {
            my $ours = exists $worker_env{$name} ? $worker_env{$name} : $ENV{$name};
            my $theirs = $sent->{$name};
            next if !defined $theirs && !defined $ours;
            next if defined $theirs && defined $ours && $theirs eq $ours;
            $env{$name} = $theirs;
        }
        return %env ? \%env : undef;
    }

    # Sent ahead of a TASK: the worker runs that task with these set
    sub send_task_env {
        my ($worker, $job) = @_;
        my $env = $job->{env} or return;
        for my $name (sort keys %$env) {
            print $worker "TASKENV $name" . (defined $env->{$name} ? "=$env->{$name}" : '') . "\n";
        }
    }
    
    my $fuse_mountpoint;
    our $has_fuse = 0;
    # Check if FUSE was detected early (before makefile parsing)
    my $fuse_early_detected = $ENV{SMAK_FUSE_DETECTED} || 0;

    if (my ($mountpoint, $fuse_port) = detect_fuse_monitor(abs_path('.'))) {
        $fuse_mountpoint = $mountpoint;
        $has_fuse = 1;
        print STDERR "Detected FUSE filesystem at $mountpoint, port $fuse_port\n" if $ENV{SMAK_DEBUG};
        unless ($fuse_early_detected) {
            # Only print this if we didn't already detect FUSE early
            print STDERR "Auto-rescan disabled (FUSE provides file notifications). Use 'rescan -auto' to enable if needed.\n";
        }
        # Connect to FUSE monitor
        $fuse_socket = IO::Socket::INET->new(
            PeerHost => '127.0.0.1',
            PeerPort => $fuse_port,
            Proto    => 'tcp',
            Timeout  => 5,
        );
        if ($fuse_socket) {
            $fuse_socket->autoflush(1);
            vprint "Connected to FUSE monitor\n";
        } else {
            print STDERR "Warning: Could not connect to FUSE monitor on port $fuse_port: $!\n";
        }
    } else {
        print STDERR "No FUSE monitor detected\n" if $ENV{SMAK_DEBUG};
        print STDERR "Auto-rescan enabled by default (no FUSE file notifications)\n" if $ENV{SMAK_DEBUG};
    }

    # Wait for initial master connection
    vprint "Waiting for master connection...\n";
    # Only while the smak that started it lives: a job-master whose smak
    # died before connecting would otherwise wait here for ever, holding the
    # caller's terminal (a make run under a pty never sees EOF).
    our $master_socket;
    {
        my $parent = getppid();
        my $sel = IO::Select->new($master_server);
        until ($master_socket) {
            if ($sel->can_read(1)) {
                $master_socket = $master_server->accept();
                last if $master_socket;
            }
            if ($parent == 1 || !kill(0, $parent)) {
                remove_connect_files();
                POSIX::_exit(1);
            }
        }
    }
    die "Failed to accept master connection\n" unless $master_socket;
    $master_socket->autoflush(1);
    vprint "Master connected
";

    # Receive environment from master
    while (my $line = <$master_socket>) {
        chomp $line;
        last if $line eq 'ENV_END';
        if ($line =~ /^ENV (\w+)=(.*)$/) {
            $worker_env{$1} = $2;
        }
    }
    vprint "Job-master received environment\n";

    # Get server info for worker process names
    my $server_pid = $$;
    chomp(my $hostname = `hostname -s 2>/dev/null` || 'localhost');

    # Set up sshfs mounts on remote hosts (before spawning workers)
    setup_remote_mounts($worker_port) if @ssh_hosts;

    # Build worker assignment list: distribute across local and remote hosts
    my @worker_assignments;
    if (@ssh_hosts) {
        # New multi-host mode: remote workers from --ssh host:N specs
        for my $rh (@ssh_hosts) {
            for (1 .. $rh->{count}) {
                push @worker_assignments, {type => 'remote', host => $rh->{host}, mount => $rh->{mount}};
            }
        }
        # Remaining workers are local
        my $remote_total = scalar @worker_assignments;
        for (1 .. ($num_workers - $remote_total)) {
            push @worker_assignments, {type => 'local'};
        }
    } elsif ($ssh_host) {
        # Legacy single-host mode: all workers on one remote host (no sshfs)
        my $mount = $remote_cd ? "$remote_cd/" . (split('/', getcwd()))[-1] : undef;
        for (1 .. $num_workers) {
            push @worker_assignments, {type => 'remote', host => $ssh_host, mount => $mount};
        }
    } else {
        # All local
        @worker_assignments = map { {type => 'local'} } 1 .. $num_workers;
    }

    # Spawn workers
    my %startup_worker_pids;
    for (my $i = 0; $i < @worker_assignments; $i++) {
        my $wa = $worker_assignments[$i];
        my $pid = fork();
        die "Cannot fork worker: $!\n" unless defined $pid;

        if ($pid == 0) {
            # Child - run worker
            my $label = $wa->{type} eq 'remote' ? "$wa->{host}" : "$hostname";
            set_process_name("smak-worker for $label:$server_pid");

            # Close inherited sockets that worker doesn't use
            close($master_socket) if $master_socket;
            close($master_server);
            close($observer_server);
            close($worker_server);

            if ($wa->{type} eq 'remote') {
                spawn_ssh_worker($wa->{host}, $worker_port, $wa->{mount});
                # spawn_ssh_worker does not return
            } else {
                # Local mode - call worker routine directly
                use SmakWorker;
                SmakWorker::run_worker('127.0.0.1', $worker_port);
                exit 99;
            }
        }
        $startup_worker_pids{$pid} = 1;
        vprint "Spawned worker $i ($wa->{type}" .
               ($wa->{type} eq 'remote' ? " on $wa->{host}" : "") .
               ", PID $pid)\n";
    }

    # Set up IO::Select for multiplexing
    $worker_server->blocking(0);
    $observer_server->blocking(0);
    $master_server->blocking(0);
    our $select = IO::Select->new($worker_server, $observer_server, $master_socket, $master_server);
    $select->add($fuse_socket) if $fuse_socket;
    my $workers_connected = 0;
    my $startup_timeout = @ssh_hosts ? 30 : 10;  # SSH workers need more time
    my $start_time = time();

    # Wait for workers to connect — proceed with partial set if some fail
    while ($workers_connected < $num_workers) {
        # On a loaded machine (the regression suite runs ~24 smaks on 4
        # cores) live workers can take longer than $startup_timeout to
        # connect; dying then showed up as "Job-master connection lost during
        # worker startup". Keep waiting while they are alive, up to a cap.
        my $waited = time() - $start_time;
        if ($waited > $startup_timeout && ($workers_connected > 0 || !%startup_worker_pids
                                           || $waited > 12 * $startup_timeout)) {
            if ($workers_connected > 0) {
                warn "$MKP: Warning: Only $workers_connected of $num_workers workers connected, proceeding\n";
                last;
            }
            die "Timeout waiting for workers to connect (0 of $num_workers succeeded)\n";
        }
        # Check if any worker children have already exited (SSH failure, etc.)
        while ((my $dead = waitpid(-1, WNOHANG)) > 0) {
            next unless delete $startup_worker_pids{$dead};
            my $exit = $? >> 8;
            warn "$MKP: Worker process $dead exited early (status $exit)\n" if $exit != 0;
            $num_workers-- if $num_workers > $workers_connected;
        }
        last if $num_workers <= $workers_connected && $workers_connected > 0;

        my @ready = $select->can_read(0.1);
        for my $socket (@ready) {
            if ($socket == $worker_server) {
                my $worker = $worker_server->accept();
                if ($worker) {
                    $worker->autoflush(1);
                    # Disable Nagle's algorithm for low latency
                    use Socket qw(IPPROTO_TCP TCP_NODELAY);
                    setsockopt($worker, IPPROTO_TCP, TCP_NODELAY, 1);
                    # Read READY signal
                    my $ready = <$worker>;
                    chomp $ready if defined $ready;
                    if ($ready eq 'READY') {
                        push @workers, $worker;
                        $worker_status{$worker} = {ready => 0, task_id => 0};  # Not ready until env sent
                        $select->add($worker);
                        $workers_connected++;
                        vprint "Worker connected ($workers_connected/$num_workers)\n";

                        # Send environment
			send_env($worker);

                        # Now worker is ready to receive tasks
                        $worker_status{$worker}{ready} = 1;
                        vprint "Worker $workers_connected environment sent, now ready\n";
                    }
                }
            }
        }
    }

    # Every worker failed to start (remote worker binary missing, fork/exec
    # failure, ...): advancing to the listen loop would leave the job-master
    # spinning forever on queued jobs it can never run (workers=0, queued>0).
    # Report and exit so the parent surfaces a clear error instead of hanging.
    if (@workers == 0 && @worker_assignments > 0) {
        my $n = scalar @worker_assignments;
        print $master_socket "JOBSERVER_NO_WORKERS all $n worker(s) failed to start\n"
            if $master_socket;
        die "$MKP: no workers available -- all $n worker(s) failed to start\n";
    }

    vprint "All workers ready. Job-master entering listen loop.\n";
    print $master_socket "JOBSERVER_WORKERS_READY\n";

    # Job queue and dependency tracking - use 'our' to avoid closure warnings
    our @job_queue;  # Queue of jobs to dispatch
    our %running_jobs;  # task_id => {target, worker, dir, command, started}
    our @child_sockets;  # Child smak connections (for CHILD_CONNECT protocol)
    our %child_job_targets;  # child_socket => { target => 1, ... } (jobs belonging to each child)
    our %target_to_child;    # target => child_socket (reverse lookup for completion tracking)
    our %child_next_job_env; # child_socket => { name => value } (its next job's own environment, CHILD_JOB_ENV)
    our %child_exit_codes;   # child_socket => max_exit_code (track failures per child)
    our %child_all_submitted; # child_socket => 1 (set when CHILD_DONE received, all jobs submitted)
    our %builtin_fork_pipes; # stringified_pipe_fh => { pid, target, pipe_fh, group? } (builtin fork children)
    our %builtin_fork_groups; # target => { total, completed, max_exit } (parallel recursive make groups)
    our %completed_targets;  # target => 1 (successfully built targets)
    our %phony_ran_this_session;  # target => 1 (phony targets that ran successfully this session)
    our %failed_targets;  # target => exit_code (failed targets)
    our %pending_composite;  # composite targets waiting for dependencies
                            # target => {deps => [list], master_socket => socket}
    our %currently_dispatched;  # target => task_id (防 duplicate dispatch tracking)
    our $next_task_id = 1;
    our $stop_requested = 0;  # Set to 1 when a job fails and keep_going is false

    # Deferred dispatch: when a dep can't be resolved yet but might appear later
    # (e.g., cross-child-relay deps in CMake builds), defer instead of failing.
    our %deferred_deps;       # target => { dep => $dep_name, since => $epoch }
    our $deferred_progress = 0;  # Incremented on each successful job completion

    # Load sticky learned orderings from prior builds
    load_learned_orderings();

    # Auto-rescan: Enable by default when FUSE is NOT detected
    # When FUSE is present, it provides file change notifications
    # When FUSE is absent, we need periodic polling to detect changes
    # Disable in dry-run mode since targets are never actually built
    our $auto_rescan = $dry_run_mode ? 0 : ($has_fuse ? 0 : 1);

    # Spawn scanner process if auto_rescan is enabled
    # Scanner runs in background and sends events using same protocol as FUSE
    our $scanner_socket;
    our $scanner_pid;
    if ($auto_rescan) {
        use Socket;
        socketpair(my $parent_sock, my $child_sock, AF_UNIX, SOCK_STREAM, PF_UNSPEC)
            or die "socketpair failed: $!";
        $parent_sock->autoflush(1);
        $child_sock->autoflush(1);

        my $job_master_pid = $$;  # Save job-master PID before forking
        $scanner_pid = fork();
        die "fork scanner failed: $!" unless defined $scanner_pid;

        if ($scanner_pid == 0) {
            # Child process - run scanner
            close($parent_sock);
            close($master_socket) if $master_socket;
            close($master_server);
            close($observer_server);
            close($worker_server);
            for my $w (@workers) {
                close($w);
            }
            auto_rescan_watcher($child_sock, \$makefile, $job_master_pid);
            exit 0;
        } else {
            # Parent process - keep parent socket
            close($child_sock);
            $scanner_socket = $parent_sock;
            $select->add($scanner_socket);
            vprint "Auto-rescan scanner spawned (PID $scanner_pid)\n";
        }
    }

    # FUSE auto-clear: Enable by default when FUSE is detected
    # When enabled, FUSE events automatically clear failed targets (like rescan -auto)
    # When disabled (unwatch), FUSE events are collected but manual rescan is needed
    our $fuse_auto_clear = $has_fuse ? 1 : 0;

    # Track last FUSE debug message to suppress consecutive duplicates
    my $last_fuse_debug_msg = '';

    # Helper functions
    # Print a job's recipe lines as make would, once per job.  Jobs queued
    # with an `echo` list print those lines; others (retries, subtasks) fall
    # back to the command unless any line was @-silenced.
    sub echo_job_command {
        my ($job) = @_;
        # (make -n prints the lines even with -s; the worker prints nothing)
        return if $job->{echoed}++ || ($silent_mode && !$dry_run_mode);
        my @lines;
        if ($job->{echo}) {
            @lines = @{$job->{echo}};
        } elsif ($dry_run_mode) {
            @lines = map { (my $l = $_) =~ s/^\s*[@+-]+//; $l } grep { /\S/ } split /\n/, $job->{command} // '';
        } elsif (!$job->{silent}) {
            @lines = map { (my $l = $_) =~ s/^\s*[+-]+//; $l }
                grep { /\S/ && !/^\s*[+-]*@/ } split /\n/, $job->{command} // '';
        }
        for my $l (@lines) {
            (my $shown = unescape_dollars($l)) =~ s/^\s+//;
            # Same channel as the workers' output, so the order holds; a
            # line continued with backslash-newline is one OUTPUT per line.
            if ($master_socket) { print $master_socket "OUTPUT $_\n" for split /\n/, $shown; }
            else                { print $stomp_prompt, "$shown\n"; }
        }
        $master_socket ? $master_socket->flush() : STDOUT->flush();
    }

    sub process_command {
        my ($cmd) = @_;
        return '' unless defined $cmd;

        # Process each line of multi-line commands
        my @processed;
        for my $line (split /\n/, $cmd) {
            next unless $line =~ /\S/;  # Skip empty lines

            # Check for - (ignore errors) prefix before stripping
            my $ignore_errors = ($line =~ /^\s*-/);

            # Strip @ (silent) and - (ignore errors) prefixes
            $line =~ s/^\s*[@+-]+//;

            next unless $line =~ /\S/;

            # If command had -, wrap it so errors don't stop the chain
            if ($ignore_errors) {
                push @processed, "($line || true)";
            } else {
                push @processed, $line;
            }
        }

        # Join multiple commands with && so they execute sequentially
        # Commands with - prefix are wrapped in (cmd || true) to not break the chain
        return join(" && ", @processed);
    }

    # Extract directories referenced in a command that might have build rules
    # Returns list of directory names that have rules and should be implicit dependencies
    sub extract_directory_deps {
        my ($command, $makefile) = @_;
        return () unless defined $command && $command =~ /\S/;

        my %dirs;

        # Look for patterns like "mv foo.d dep/foo.d" or references to "somedir/somefile"
        # Extract directory components from destination paths
        while ($command =~ m{\b(?:mv|cp)\s+\S+\s+(\S+/)[^\s/]*}g) {
            my $dir = $1;
            $dir =~ s{/$}{};  # Remove trailing slash
            $dirs{$dir} = 1 if $dir =~ /^\w+$/;  # Only simple directory names
        }

        # Filter to directories that have build rules
        my @result;
        for my $dir (keys %dirs) {
            my $key = "$makefile\t$dir";
            # (not an existing directory, nor a .PHONY target of that name:
            # git's `gitweb` phony builds gitweb/*, whose recipes
            # `mv $@+ $@` then depended on it - a cycle)
            next if -d $dir || is_declared_phony($dir);
            if (exists $fixed_deps{$key} || exists $pattern_deps{$key} || exists $pseudo_deps{$key}) {
                push @result, $dir;
            }
        }

        return @result;
    }

    # Split a command string into external commands and trailing builtins
    # Returns (external_parts_arrayref, trailing_builtins_arrayref)
    sub split_command_parts {
        my ($command) = @_;
        return ([], []) unless defined $command && $command =~ /\S/;

        # First, split on newlines - each recipe line is a separate command
        my @lines = split(/\n/, $command);
        my @external_parts;
        my @trailing_builtins;
        my $in_trailing_builtins = 0;

        # Process each line (from end to start to detect trailing builtins)
        for my $i (reverse 0 .. $#lines) {
            my $line = $lines[$i];
            $line =~ s/^\s+|\s+$//g;
            next unless $line =~ /\S/;  # Skip empty lines

            my $clean_line = $line;
            $clean_line =~ s/^[@+-]+//;  # Strip prefixes for checking

            # Check if splitting on && would be unsafe:
            # 1. Line contains 'cd' - cd changes directory only within its subprocess
            # 2. Line contains shell control flow (if/then/fi/while/do/done/for/case)
            #    where && is a logical operator in a condition, not a command separator
            my @line_parts = do { my @t = split_shell_list($line, 1); @t[grep { $_ % 2 == 0 } 0 .. $#t] };
            my $keep_together = 0;
            if ($line =~ /\x00BSNL\x00/) {
                $keep_together = 1;   # continued over lines: one shell command
            } elsif ($line =~ /\b(?:if|then|elif|else|fi|while|until|do|done|for|case|esac)\b/) {
                $keep_together = 1;
            } elsif ($line =~ /(?:\$|\x00DOLLAR\x00)[{(]?\w|`/ || $line =~ /(?:^|[;&|]\s*)[A-Za-z_]\w*=/) {
                # Shell variables / command substitution (automake's
                # `depbase=...; $(LTCOMPILE) ... -MF $depbase.Tpo && mv $depbase.Tpo ...`):
                # the parts share shell state, so they must run in one shell.
                $keep_together = 1;
            } else {
                for my $part (@line_parts) {
                    my $clean_part = $part;
                    $clean_part =~ s/^\s*[@+-]+//;
                    if ($clean_part =~ /^\s*cd\b/) {
                        $keep_together = 1;
                        last;
                    }
                }
            }

            if ($keep_together) {
                # Keep the entire line together (don't split on &&)
                $in_trailing_builtins = 0;
                unshift @external_parts, $line;
            } elsif (@line_parts == 1) {
                # Single command (no &&)
                if ($clean_line =~ /^\s*(rm|mkdir|mv|cp|echo|true|false|:|touch)\b/) {
                    if (!$in_trailing_builtins && $i == $#lines) {
                        unshift @trailing_builtins, $line;
                        $in_trailing_builtins = 1;
                    } elsif ($in_trailing_builtins) {
                        unshift @trailing_builtins, $line;
                    } else {
                        unshift @external_parts, $line;
                    }
                } else {
                    $in_trailing_builtins = 0;
                    unshift @external_parts, $line;
                }
            } else {
                # Multiple commands joined by && - split them
                # Collect in forward order, then unshift as a batch to preserve
                # left-to-right ordering within the line
                $in_trailing_builtins = 0;
                my @parts_in_order;
                for my $part (@line_parts) {
                    $part =~ s/^\s+|\s+$//g;
                    next unless $part =~ /\S/;
                    push @parts_in_order, $part;
                }
                unshift @external_parts, @parts_in_order;
            }
        }

        return (\@external_parts, \@trailing_builtins);
    }

    sub expand_job_command {
        my ($cmd, $target, $deps_ref, $dir, $oo_ref) = @_;
        return '' unless defined $cmd && $cmd =~ /\S/;

        my @deps = $deps_ref ? @$deps_ref : ();
        my @oo = $oo_ref ? @$oo_ref : ();
        $dir //= '.';

        # Debug: Show what deps we're expanding with
        if ($ENV{SMAK_DEBUG} && @deps) {
            print STDERR "DEBUG expand_job_command: target='$target', deps=(" . join(", ", @deps) . "), dir='$dir'\n";
        }

        # Convert $MV{VAR} to $(VAR) for expansion
        my $converted = format_output($cmd);

        # Compute first prerequisite ($<) before variable expansion
        # so automatic variables are available for functions like $(notdir $@)
        my $first_prereq = '';
        for my $dep (@deps) {
            next if $dep =~ /dirstamp$/;
            next if $dep =~ /\.deps\//;
            # GNU make records prerequisite names without a leading ./
            # (`%.o: $(srcdir)/../lib/%.cc` with srcdir=. gives ../lib/x.cc);
            # a VPATH search result keeps its directory as written.
            my $name = $dep;
            $name =~ s{^(?:\./)+(?=.)}{} unless $vpath_found{$dep};
            $first_prereq = resolve_vpath($name, $dir);
            last;
        }

        # Set automatic variable context so expand_vars can resolve $@, $<, etc.
        # inside function arguments (e.g., $(notdir $@) in recursively-expanded vars)
        local %auto_vars = (
            '@' => $target,
            '<' => $first_prereq,
            '^' => join(' ', do { my %s; grep { !$s{$_}++ } @deps }),
            '+' => join(' ', @deps),
            '|' => join(' ', do { my %s; grep { !$s{$_}++ } @oo }),
            # Expanded when queued, before prerequisites are rebuilt: include
            # the ones still being built, not only those already newer.
            '?' => join(' ', newer_prereqs($target, \@deps, $dir, 1)),
        );

        # Expand variables (auto vars are resolved inside expand_vars)
        my $expanded = expand_vars($converted);
        $expanded =~ s/\\\n/\x00BSNL\x00/g;   # continued, not split (see build_target)

        # Debug: Show expanded command for compilation targets
        if ($ENV{SMAK_DEBUG} && $target =~ /\.o$/) {
            print STDERR "DEBUG expand_job_command result for '$target': first_prereq='$first_prereq'\n";
            # Show full command for debugging
            my $cmd_preview = $expanded;
            $cmd_preview =~ s/\n/\\n/g;
            print STDERR "DEBUG expand_job_command FULL: $cmd_preview\n";
        }

        return $expanded;
    }

    # Assert that a command has no unexpanded makefile variables.
    # Called before sending commands to workers - any unexpanded variables
    # indicate a bug in the expansion pipeline.
    sub assert_no_unexpanded_vars {
        my ($cmd, $target, $context) = @_;
        return unless defined $cmd && $cmd =~ /\S/;
        $context //= 'dispatch';

        # $MV{VAR} is smak's internal pre-expansion format - always a bug if present
        if ($cmd =~ /\$MV\{([^}]+)\}/) {
            die "ASSERTION FAILED [$context]: Unexpanded \$MV{$1} in command for target '$target':\n$cmd\n";
        }

        # Check for make automatic variables that should have been expanded:
        # $@ (target), $< (first prereq), $^ (all prereqs), $* (stem)
        # But $@ is valid shell ("$@" = all args), so only flag bare occurrences
        # that look like make usage (not inside double-quotes preceded by \)
        for my $var (qw($@ $< $^ $*)) {
            my $escaped = quotemeta($var);
            # Match the variable NOT preceded by \ and NOT inside $(...) shell syntax
            if ($cmd =~ /(?<!\\)${escaped}(?![{(a-zA-Z0-9_])/) {
                # $@ in shell is common ("$@"), so skip it
                next if $var eq '$@';
                warn "WARNING [$context]: Possible unexpanded automatic variable '$var' in command for target '$target':\n$cmd\n";
            }
        }

        # Check for $(ALLCAPS_VAR) patterns that look like makefile variables
        # Skip: $(shell ...), $(wildcard ...), and lowercase/mixed-case (likely shell subcommands)
        while ($cmd =~ /\$\(([A-Z][A-Z0-9_]*)\)/g) {
            my $var = $1;
            # These are common make functions, not variables - skip them
            next if $var =~ /^(SHELL|MAKE|MAKEFLAGS|MFLAGS|CURDIR|MAKELEVEL)$/;
            warn "WARNING [$context]: Possible unexpanded makefile variable '\$($var)' in command for target '$target':\n$cmd\n";
        }
    }

    sub is_phony_target {
        my ($target) = @_;

        # Check if target is in any .PHONY dependencies (check all makefiles)
        for my $key (keys %pseudo_deps) {
            if ($key =~ /\t\.PHONY$/) {
                my @phony_targets = @{$pseudo_deps{$key}};
                return 1 if grep { $_ eq $target } @phony_targets;
            }
        }

        # Auto-detect common phony target names
        if (is_conventional_phony($target)) {
            return 1;
        }

        return 0;
    }

    sub is_target_pending {
        my ($target) = @_;

        # Phony targets should never be considered pending from cache
        # They must always run when requested
        if (is_phony_target($target)) {
            # Check if actively running/queued
            # If status is 'done', remove from in_progress so it can run again
            if (exists $in_progress{$target}) {
                my $status = $in_progress{$target} // 'undef';
                if ($status eq 'done') {
                    # Phony target completed, allow it to be queued again
                    delete $in_progress{$target};
                    print STDERR "DEBUG is_target_pending: '$target' was done, removed from in_progress [PHONY]\n" if $ENV{SMAK_DEBUG};
                    return 0;
                }
                # Still actively running or in another non-done state
                print STDERR "DEBUG is_target_pending: '$target' in in_progress (status='$status') [PHONY]\n" if $ENV{SMAK_DEBUG};
                return 1;
            }

            for my $job (@job_queue) {
                if ($job->{target} eq $target) {
                    print STDERR "DEBUG is_target_pending: '$target' in job_queue [PHONY]\n" if $ENV{SMAK_DEBUG};
                    return 1;
                }
            }

            for my $task_id (keys %running_jobs) {
                if ($running_jobs{$task_id}{target} eq $target) {
                    print STDERR "DEBUG is_target_pending: '$target' in running_jobs [PHONY]\n" if $ENV{SMAK_DEBUG};
                    return 1;
                }
            }

            print STDERR "DEBUG is_target_pending: '$target' NOT pending [PHONY]\n" if $ENV{SMAK_DEBUG};
            return 0;
        }

        # Check if already completed
        if (exists $completed_targets{$target}) {
            print STDERR "DEBUG is_target_pending: '$target' in completed_targets\n" if $ENV{SMAK_DEBUG};
            return 1;
        }

        # Check if in progress (includes queued, running, and pending composite targets)
        if (exists $in_progress{$target}) {
            my $status = $in_progress{$target} // 'undef';
            print STDERR "DEBUG is_target_pending: '$target' in in_progress (status='$status')\n" if $ENV{SMAK_DEBUG};
            return 1;
        }

        # Check if already in queue
        for my $job (@job_queue) {
            if ($job->{target} eq $target) {
                print STDERR "DEBUG is_target_pending: '$target' in job_queue\n" if $ENV{SMAK_DEBUG};
                return 1;
            }
        }

        # Check if currently running
        for my $task_id (keys %running_jobs) {
            if ($running_jobs{$task_id}{target} eq $target) {
                print STDERR "DEBUG is_target_pending: '$target' in running_jobs\n" if $ENV{SMAK_DEBUG};
                return 1;
            }
        }

        print STDERR "DEBUG is_target_pending: '$target' NOT pending\n" if $ENV{SMAK_DEBUG};
        return 0;
    }

    sub broadcast_observers {
        my ($msg) = @_;
        for my $obs (@observers) {
            print $obs "$msg\n";
        }
    }

    # Look up the dispatch state of a target.  Builds index hashes on
    # first call per STATUS request so repeated lookups are O(1).
    sub target_dispatch_state {
        my ($target, $queued_idx, $running_idx) = @_;
        return "completed"                          if exists $completed_targets{$target};
        return "failed"                             if exists $failed_targets{$target};
        return "in_progress:$in_progress{$target}"  if exists $in_progress{$target};
        return "queued"                             if exists $queued_idx->{$target};
        return "running:task$running_idx->{$target}" if exists $running_idx->{$target};
        return "unknown";
    }

    # Build lookup indexes for queued and running targets (avoids
    # grep-in-loop O(n*m) when reporting per-target state).
    sub build_status_indexes {
        my %queued;
        for my $qj (@job_queue) {
            $queued{$qj->{target}} = 1;
        }
        my %running;
        for my $tid (keys %running_jobs) {
            $running{$running_jobs{$tid}{target}} = $tid;
        }
        return (\%queued, \%running);
    }

    # Print child-relay detail lines to $fh.  $max_detail controls how
    # many per-target state lines to show (0 = summary only).
    sub print_child_relay_status {
        my ($fh, $max_detail, $queued_idx, $running_idx) = @_;
        for my $cs (@child_sockets) {
            my $submitted = $child_all_submitted{$cs} ? "yes" : "no";
            my $job_count = exists $child_job_targets{$cs} ? scalar(keys %{$child_job_targets{$cs}}) : 0;
            my $exit = $child_exit_codes{$cs} // '-';
            print $fh "  CHILD all_submitted=$submitted pending=$job_count exit=$exit\n";
            if ($job_count > 0 && $job_count <= $max_detail) {
                for my $t (sort keys %{$child_job_targets{$cs}}) {
                    my $state = target_dispatch_state($t, $queued_idx, $running_idx);
                    print $fh "    $t ($state)\n";
                }
            } elsif ($job_count > $max_detail && $max_detail > 0) {
                my @targets = sort keys %{$child_job_targets{$cs}};
                my $show = $max_detail < 5 ? $max_detail : 5;
                for my $t (@targets[0 .. $show - 1]) {
                    print $fh "    $t\n";
                }
                print $fh "    ... and " . ($job_count - $show) . " more\n";
            }
        }
    }

    sub send_status {
        my ($socket) = @_;
        my ($qi, $ri) = build_status_indexes();
        print $socket "STATUS_START\n";
        print $socket "WORKERS " . scalar(@workers) . "\n";
        print $socket "QUEUED " . scalar(@job_queue) . "\n";
        print $socket "RUNNING " . scalar(keys %running_jobs) . "\n";
        print $socket "BUILTIN_FORKS " . scalar(keys %builtin_fork_pipes) . "\n";
        print $socket "CHILD_RELAYS " . scalar(@child_sockets) . "\n";
        print_child_relay_status($socket, 20, $qi, $ri);
        print $socket "DISPATCH_LAYER current=$current_dispatch_layer max=$max_dispatch_layer\n";
        for my $li (0 .. $max_dispatch_layer) {
            my $lr = $job_layers[$li];
            my $count = $lr ? scalar(@$lr) : 0;
            next if $count == 0;
            print $socket "  layer $li: $count jobs\n";
        }
        # Show first few queue entries with their layer assignments
        if (@job_queue > 0) {
            my $show_max = @job_queue < 10 ? $#job_queue : 9;
            print $socket "QUEUE_SAMPLE (first " . ($show_max + 1) . " of " . scalar(@job_queue) . "):\n";
            for my $qi (0 .. $show_max) {
                my $qj = $job_queue[$qi];
                my $layer = $qj->{layer} // '?';
                my $fc = $qj->{from_child} ? 'child' : 'local';
                my $cmd_preview = substr($qj->{command} // '', 0, 60);
                $cmd_preview =~ s/\n/ /g;
                print $socket "  [$qi] layer=$layer $fc $qj->{target}  cmd=$cmd_preview\n";
            }
        }
        # Worker readiness
        for my $wi (0 .. $#workers) {
            my $w = $workers[$wi];
            my $ready = $worker_status{$w}{ready} ? "ready" : "busy";
            print $socket "  WORKER[$wi] $ready\n";
        }
        print $socket "COMPLETED " . scalar(keys %completed_targets) . "\n";
        print $socket "FAILED " . scalar(keys %failed_targets) . "\n";
        print $socket "STATUS_END\n";
        $socket->flush();
    }

    sub shutdown_workers {
        for my $worker (@workers) {
            print $worker "SHUTDOWN\n";
        }
        cleanup_remote_mounts();
    }

    # Set up sshfs mounts on remote hosts so workers can access build directory.
    # For each unique host in @ssh_hosts, creates /tmp/smak-<port>/<dirname>/
    # and mounts the local build directory via sshfs.
    # Requires: sshfs on remote, SSH keys for bidirectional auth.
    sub setup_remote_mounts {
        my ($worker_port) = @_;
        return unless @ssh_hosts;

        my $local_dir = getcwd();
        my $dir_name = (split('/', $local_dir))[-1];
        my $local_user = $ENV{USER} || (getpwuid($<))[0];
        my $mount_id = "smak-$worker_port";

        # Deduplicate hosts (multiple entries for same host share one mount)
        my %seen_hosts;
        for my $rh (@ssh_hosts) {
            next if $seen_hosts{$rh->{host}}++;

            # Skip if --cd was specified (user knows the remote path)
            if ($remote_cd) {
                $rh->{mount} = "$remote_cd/$dir_name";
                next;
            }

            my $host = $rh->{host};
            my $mount_base = "/tmp/$mount_id";
            my $mount_dir = "$mount_base/$dir_name";

            # Set up sshfs on remote host.
            # $SSH_CLIENT is set by sshd and contains the connecting IP.
            my $setup_cmd = "mkdir -p $mount_dir && " .
                "(mountpoint -q $mount_dir 2>/dev/null || " .
                "sshfs ${local_user}\@\$(echo \$SSH_CLIENT | cut -d' ' -f1):${local_dir} $mount_dir " .
                "-o reconnect,ServerAliveInterval=15)";

            print STDERR "Setting up sshfs mount on $host: $mount_dir\n" if $ENV{SMAK_DEBUG};
            my $rc = system('ssh', '-o', 'BatchMode=yes', $host, $setup_cmd);
            if ($rc != 0) {
                die "Failed to set up sshfs mount on $host (exit $rc).\n" .
                    "Ensure: sshfs installed on $host, SSH keys allow $host to connect back.\n";
            }
            vprint "sshfs mount on $host: $mount_dir\n";
            $rh->{mount} = $mount_dir;
        }

        # Propagate mount to all entries for same host
        my %host_mount;
        for my $rh (@ssh_hosts) {
            $host_mount{$rh->{host}} = $rh->{mount} if $rh->{mount};
        }
        for my $rh (@ssh_hosts) {
            $rh->{mount} //= $host_mount{$rh->{host}};
        }
    }

    # Unmount sshfs and clean up on remote hosts
    sub cleanup_remote_mounts {
        return unless @ssh_hosts;
        return if $remote_cd;  # No sshfs mounts if --cd was used

        my %cleaned;
        for my $rh (@ssh_hosts) {
            next unless $rh->{mount};
            next if $cleaned{$rh->{host}}++;
            my $mount_dir = $rh->{mount};
            my $mount_base = $mount_dir;
            $mount_base =~ s=/[^/]+$==;  # parent dir
            my $cleanup = "fusermount -u $mount_dir 2>/dev/null; " .
                          "rmdir $mount_dir $mount_base 2>/dev/null; true";
            system('ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=5',
                   $rh->{host}, $cleanup);
        }
    }

    # Spawn a single SSH worker process.  Caller must be in the forked child.
    # Does not return (calls exec).
    sub spawn_ssh_worker {
        my ($host, $worker_port, $mount_dir) = @_;

        my $remote_port = 30000 + int(rand(10000));
        # SMAK_WORKER_CONNECT=addr:port — the remote worker dials this address
        # directly (job-master exposed via SMAK_WORKER_BIND); skip the -R
        # tunnel.  For hosts whose sshd lands in a jump environment (e.g. a
        # Cygwin front-end with the worker in WSL behind NAT), tunnels bound
        # on the front-end loopback are unreachable from the worker anyway.
        my $direct = $ENV{SMAK_WORKER_CONNECT};
        my @ssh_cmd = $direct
            ? ('ssh', '-n', $host)
            : ('ssh', '-n', '-R', "$remote_port:127.0.0.1:$worker_port", $host);
        my $connect_addr = $direct || "127.0.0.1:$remote_port";

        # Localhost shares our filesystem: run the real local worker binary
        # against the actual cwd -- no ~/.cache staging, no sshfs round-trip.
        if ($host =~ /^(?:localhost|127\.0\.0\.1|::1)$/) {
            my $cwd = Cwd::getcwd();
            push @ssh_cmd, "$bin_dir/smak-worker -cd " . quotemeta($cwd)
                         . " $connect_addr";
            exec(@ssh_cmd);
            die "Failed to exec SSH worker on $host: $!\n";
        }

        # Build remote command - try SMAK_REMOTE_PATH, then ~/.cache/smak default
        my $remote_worker;
        if ($ENV{SMAK_REMOTE_PATH}) {
            $remote_worker = "$ENV{SMAK_REMOTE_PATH}/smak-worker";
        } else {
            $remote_worker = '~/.cache/smak/smak-worker';
        }

        if ($mount_dir) {
            push @ssh_cmd, "$remote_worker -cd $mount_dir $connect_addr";
        } else {
            # No mount specified — auto-mount via sshfs through forwarded SSH port.
            # Mount the PARENT directory so the project dir name is preserved
            # (scripts may look for their root directory by name).
            use File::Basename;
            my $project = $project_root || Cwd::getcwd();
            my $parent_dir = dirname($project);
            my $project_name = basename($project);
            my $local_path = Cwd::getcwd();
            chomp(my $local_user = `whoami`);
            my $sshfs_port = 30000 + int(rand(10000));
            splice(@ssh_cmd, 2, 0, '-R', "$sshfs_port:127.0.0.1:22");
            # Try same absolute path first; if not writable, use ~/.cache/smak/mnt
            # as a fallback so we don't require root-owned dirs to be writable.
            my $sshfs_opts = "-p $sshfs_port -o StrictHostKeyChecking=no -o reconnect";
            my $sshfs_src = "${local_user}\@127.0.0.1:${parent_dir}";
            # The setup script determines the mount point and sets SMAK_PATH_REMAP
            # so the worker can translate absolute paths from the job server.
            my $setup = "if mkdir -p $parent_dir 2>/dev/null && test -w $parent_dir; then " .
                "MNT=$parent_dir; " .
                "else " .
                "MNT=\$HOME/.cache/smak/mnt${parent_dir}; mkdir -p \$MNT; " .
                "export SMAK_PATH_REMAP='${parent_dir}:'\$MNT; " .
                "fi; " .
                "mountpoint -q \$MNT 2>/dev/null || " .
                "sshfs $sshfs_opts $sshfs_src \$MNT; ";
            push @ssh_cmd, "${setup}$remote_worker -cd \$MNT/$project_name $connect_addr";
        }
        exec(@ssh_cmd);
        die "Failed to exec SSH worker on $host: $!\n";
    }

    sub wait_for_worker_done {
	my ($ready_worker) = @_;
	print STDERR "wait_for_worker_done: NIY\n";
    }

    # Verify that a target file actually exists on disk
    # Retries with fsync if needed to handle filesystem buffering delays
    # Handles compound targets (e.g., "parse.cc&parse.h") by checking all parts
    sub verify_target_exists {
        my ($target, $dir) = @_;

        # Handle compound targets (multi-output pattern rules)
        # A compound target like "parse.cc&parse.h" means both files must exist
        if ($target =~ /&/) {
            my @parts = split(/&/, $target);
            for my $part (@parts) {
                return 0 unless verify_target_exists($part, $dir);
            }
            return 1;
        }

        # Construct full path (child relay targets are already absolute)
        my $target_path = ($target =~ m{^/}) ? $target : ($dir ? "$dir/$target" : $target);

        # First quick check
        return 1 if -e $target_path;

        # FUSE filesystems may have significant caching delays
        # Use longer retries and delays for FUSE
        my $max_attempts = $has_fuse ? 10 : 3;
        my $delay_multiplier = $has_fuse ? 0.05 : 0.01;  # 50ms vs 10ms per attempt

        # If not found, try syncing the directory and retry
        # This handles cases where the file is buffered but not yet visible
        for my $attempt (1..$max_attempts) {
            # Sync the directory to flush filesystem buffers
            if ($dir && -d $dir) {
                # Open and sync the directory
                if (opendir(my $dh, $dir)) {
                    # On Linux, we can't fsync a directory handle directly in Perl
                    # But closing will flush some buffers
                    closedir($dh);
                }
            }

            # Delay to allow filesystem to catch up
            # FUSE: 50ms, 100ms, 150ms, ... up to 500ms (total 2.75s)
            # Local: 10ms, 20ms, 30ms (total 60ms)
            select(undef, undef, undef, $delay_multiplier * $attempt);

            return 1 if -e $target_path;

            vprint "Warning: Target '$target' not found at '$target_path', retry $attempt/$max_attempts\n";
        }

        # Final check
        if (-e $target_path) {
            print STDERR "Target '$target' found after retries\n";
            return 1;
        }

        vprint "ERROR: Target '$target' does not exist at '$target_path' after task completion\n";
        return 0;
    }

    # Compute layer for a target based on its dependencies
    # Layer 0 = leaves (no buildable deps), higher layers depend on lower layers
    # Returns the layer number for this target
    sub compute_target_layer {
        my ($deps_ref, $seen) = @_;
        my $max_dep_layer = -1;
        $seen //= {};

        for my $dep (@$deps_ref) {
            next unless defined $dep && $dep =~ /\S/;
            # If dependency has a layer, it needs building
            if (exists $target_layer{$dep}) {
                my $dep_layer = $target_layer{$dep};
                $max_dep_layer = $dep_layer if $dep_layer > $max_dep_layer;
            } elsif ($pending_composite{$dep} && !$seen->{$dep}++) {
                # A recipe-less target (zstd's `lib: libzstd.a libzstd`) has no
                # job of its own: count its prerequisites, or a job depending
                # on it (`lib-release`) sits in their layer, which then never
                # drains.
                my $dep_layer = compute_target_layer($pending_composite{$dep}{deps}, $seen) - 1;
                $max_dep_layer = $dep_layer if $dep_layer > $max_dep_layer;
            }
            # Source files (no layer) don't contribute
        }

        # Our layer is one above our highest dependency
        return $max_dep_layer + 1;
    }

    # Add a job to the appropriate layer
    sub add_job_to_layer {
        my ($job, $layer) = @_;

        # Track the target's layer
        $target_layer{$job->{target}} = $layer;

        # Update max layer if needed
        if ($layer > $max_dispatch_layer) {
            $max_dispatch_layer = $layer;
        }

        # Initialize layer array if needed
        $job_layers[$layer] //= [];

        # Add job to layer
        push @{$job_layers[$layer]}, $job;

        # Also add to flat queue for compatibility during transition
        push @job_queue, $job;

        print STDERR "DEBUG: Added '$job->{target}' to layer $layer\n" if $ENV{SMAK_DEBUG};
    }

    # Remove a job from both flat queue and layer queue
    # Call this instead of splice(@job_queue, ...) to keep queues in sync
    sub remove_job_from_queues {
        my ($job_index, $job) = @_;

        # Remove from flat queue
        splice(@job_queue, $job_index, 1) if defined $job_index && $job_index >= 0;

        # Remove from layer queue
        my $job_layer = $job->{layer} // 0;
        if ($job_layers[$job_layer]) {
            my $target = $job->{target};
            @{$job_layers[$job_layer]} = grep { $_->{target} ne $target } @{$job_layers[$job_layer]};
        }
    }

    # Recursively queue a target and all its dependencies
    our @recurse_log; # for debug
    our $recurse_limit = 20;
    # The target whose prerequisite queue_target_recursive is looking at
    our $jm_needed_by;

    # make's "No rule to make target 'b', needed by 'a'.": the target fails;
    # without -k the build stops (as for a failed recipe).
    sub jm_unmakeable {
        my ($full_target, $target) = @_;
        print STDERR "$MKP: *** No rule to make target '$target'"
            . (defined $jm_needed_by ? ", needed by '$jm_needed_by'" : '')
            . ($keep_going ? ".\n" : ".  Stop.\n");
        $in_progress{$full_target} = "failed";
        $failed_targets{$full_target} = 2;
        $Smak::max_exit_code = 2 if ($Smak::max_exit_code // 0) < 2;
        if (!$stop_requested && note_job_failure()) {
            $stop_requested = 1;
            @job_queue = ();
            for my $comp_target (keys %pending_composite) {
                $in_progress{$comp_target} = "failed";
                $failed_targets{$comp_target} = 2;
            }
            %pending_composite = ();
            fail_all_child_relays(2);
        } else {
            fail_dependent_composite_targets($full_target, 2);
        }
    }

    # A target not made because a prerequisite failed: the client says
    # "Target 'X' not remade because of errors." for a goal under -k.
    sub jm_not_remade {
        my ($target, $sock) = @_;
        $sock //= $master_socket;
        print $sock "NOT_REMADE $target\n" if $sock && defined fileno($sock);
    }

    sub queue_target_recursive {
        my ($target, $dir, $msocket, $depth, $prefix) = @_;
        return if $stop_requested;   # the build stops: nothing more is queued
        $msocket ||= $master_socket;  # Use provided or fall back to global
        $prefix //= '';  # Path prefix from project root (e.g., "ivlpp" for targets in ivlpp/)

        # Compute full target path for storage/tracking
        my $full_target = target_with_prefix($target, $prefix);

        # FIRST: Skip source control files entirely (prevents infinite recursion)
        # Check for ,v suffix (RCS) or other source control patterns
        for my $ext (keys %source_control_extensions) {
            if ($target =~ /\Q$ext\E/) {
                print STDERR "Skipping source control target: $target (contains $ext)\n" if $ENV{SMAK_DEBUG};
                return;
            }
        }

        # Check for source control directory recursion (RCS/RCS/, SCCS/SCCS/, s.s., etc.)
        if (has_source_control_recursion($target)) {
            print STDERR "Skipping recursive source control target: $target\n" if $ENV{SMAK_DEBUG};
            return;
        }

        # Skip inactive implicit rule patterns (e.g., RCS/SCCS if not present in project)
        if (is_inactive_pattern($target)) {
            print STDERR "Skipping inactive pattern target: $target\n" if $ENV{SMAK_DEBUG};
            return;
        }

        # Skip if already handled (use full_target for tracking)
        return if is_target_pending($full_target);

        # Check if target is assumed (marked as already built)
        if (exists $assumed_targets{$full_target}) {
            $completed_targets{$full_target} = 1;
            $in_progress{$full_target} = "done";
            warn "Target '$full_target' is assumed (marked as already built), skipping\n" if $ENV{SMAK_DEBUG};
            return;
        }

	$recurse_log[$depth] = "${dir}:$full_target";

        # Lookup dependencies
        my $key = "$makefile\t$target";
        my @deps;
        my $rule = '';
        my $stem = $static_stem{$key} // '';   # static pattern rule: $*

        my $has_fixed_deps = 0;
        if (exists $fixed_deps{$key}) {
            @deps = @{$fixed_deps{$key} || []};
            $rule = $fixed_rule{$key} || '';
            $has_fixed_deps = 1;
        } elsif (exists $pattern_deps{$key}) {
            my $deps_ref = $pattern_deps{$key} || [];
            my $rule_ref = $pattern_rule{$key} || '';
            # Handle both single variant and multiple variants
            # For deps: if first element is an array, we have multiple variants, use first
            @deps = (ref($deps_ref) eq 'ARRAY' && ref($deps_ref->[0]) eq 'ARRAY') ?
                    @{$deps_ref->[0]} :
                    (ref($deps_ref) eq 'ARRAY' ? @$deps_ref : ());
            # For rule: if it's an array, use first variant
            $rule = ref($rule_ref) eq 'ARRAY' ? $rule_ref->[0] : $rule_ref;
        } elsif (exists $pseudo_deps{$key}) {
            @deps = @{$pseudo_deps{$key} || []};
            $rule = $pseudo_rule{$key} || '';
        }

        # Grouped targets: one queued with the group's recipe, the others wait for it
        if ($rule && $rule =~ /\S/ && (my $g = $grouped_siblings{$key})) {
            my ($first) = grep { $_ ne $target && (is_target_pending(target_with_prefix($_, $prefix))
                                 || $completed_targets{target_with_prefix($_, $prefix)}) } @$g;
            if (defined $first) {
                @deps = ($first);
                $rule = '';
            }
        }

        # Track which pattern rule matched (for multi-output detection)
        my $matched_pattern_key;
        my $matched_variant = 0;

        # If we have fixed deps but no rule, try suffix rules first, then pattern rules
        if ($has_fixed_deps && !($rule && $rule =~ /\S/)) {
            print STDERR "Target '$target' in fixed_deps but no rule, checking for suffix/pattern rules\n" if $ENV{SMAK_DEBUG};

            # Try suffix rules FIRST (they take precedence over built-in pattern rules)
            if ($target =~ /^(.+)(\.[^.\/]+)$/) {
                my ($base, $target_suffix) = ($1, $2);
                for my $source_suffix (@suffixes) {
                    my $suffix_key = "$makefile\t$source_suffix\t$target_suffix";
                    if (exists $suffix_rule{$suffix_key}) {
                        my $source = "$base$source_suffix";
                        my $resolved_source = resolve_vpath($source, $dir);
                        # Check if source exists OR can be built via another suffix rule
                        # (e.g., .l.c: rule can build lexer.c from lexer.l for .c.o:)
                        my $source_exists = (-f $resolved_source || -f "$dir/$source");
                        my $source_can_build = !$source_exists && can_build_from_suffix_rule($source, $makefile);
                        if ($source_exists || $source_can_build) {
                            $stem = $base;
                            # The suffix rule's source is $< and goes first,
                            # ahead of explicit prerequisites like `foo.o: foo.h`.
                            @deps = ($source, grep { $_ ne $source } @deps);
                            $rule = $suffix_rule{$suffix_key};
                            my $suffix_deps_ref = $suffix_deps{$suffix_key};
                            if ($suffix_deps_ref && @$suffix_deps_ref) {
                                my @suffix_deps_expanded = map {
                                    my $d = $_;
                                    $d =~ s/%/$stem/g;
                                    $d;
                                } @$suffix_deps_ref;
                                push @deps, @suffix_deps_expanded;
                            }
                            print STDERR "Using suffix rule $source_suffix$target_suffix for $target (source " . ($source_exists ? "exists" : "can be built") . ", job master)\n" if $ENV{SMAK_DEBUG};
                            last;
                        }
                    }
                }
            }

            # Fall back to pattern rules if no suffix rule found
            if (!($rule && $rule =~ /\S/)) {
            if (my $m = implicit_search($target, [@deps], 0, 0, undef, $dir)) {
                my $rr = $pattern_rule{$m->{pkey}};
                $rule = (ref($rr) eq 'ARRAY' ? $rr->[$m->{variant}] : $rr) // '';
                $stem = $m->{stem};
                $matched_pattern_key = $m->{pkey};
                $matched_variant = $m->{variant};
                # the pattern's prerequisites first ($<)
                my %new_set = map { $_ => 1 } @{$m->{deps}};
                @deps = grep { !$new_set{$_} } @deps;
                unshift @deps, @{$m->{deps}};
                print STDERR "Found pattern rule for target '$target' (variant=$m->{variant} stem='$stem')\n" if $ENV{SMAK_DEBUG};
            }
            }  # End of pattern rule fallback block
        }

        # If still no deps/rule, try suffix rules first, then pattern rules
        if (!$has_fixed_deps && !@deps) {
            # Try suffix rules FIRST (they take precedence over built-in pattern rules)
            if ($target =~ /^(.+)(\.[^.\/]+)$/) {
                my ($base, $target_suffix) = ($1, $2);
                for my $source_suffix (@suffixes) {
                    my $suffix_key = "$makefile\t$source_suffix\t$target_suffix";
                    if (exists $suffix_rule{$suffix_key}) {
                        my $source = "$base$source_suffix";
                        my $resolved_source = resolve_vpath($source, $dir);
                        # Check if source exists OR can be built (has a rule or suffix chain)
                        my $source_exists = (-f $resolved_source || -f "$dir/$source");
                        my $source_key = "$makefile\t$source";
                        my $source_can_be_built = !$source_exists && (
                            exists $fixed_rule{$source_key} ||
                            exists $pattern_rule{$source_key} ||
                            can_build_from_suffix_rule($source, $makefile)
                        );
                        if ($source_exists || $source_can_be_built) {
                            $stem = $base;
                            push @deps, $source unless grep { $_ eq $source } @deps;
                            $rule = $suffix_rule{$suffix_key};
                            my $suffix_deps_ref = $suffix_deps{$suffix_key};
                            if ($suffix_deps_ref && @$suffix_deps_ref) {
                                my @suffix_deps_expanded = map {
                                    my $d = $_;
                                    $d =~ s/%/$stem/g;
                                    $d;
                                } @$suffix_deps_ref;
                                push @deps, @suffix_deps_expanded;
                            }
                            print STDERR "Using suffix rule $source_suffix$target_suffix for $target (source " . ($source_exists ? "exists" : "can be built") . ")\n" if $ENV{SMAK_DEBUG};
                            last;
                        }
                    }
                }
            }

            # Fall back to pattern rules if no suffix rule found
            if (!($rule && $rule =~ /\S/)) {
            if (my $m = implicit_search($target, [], 0, 0, undef, $dir)) {
                my $rr = $pattern_rule{$m->{pkey}};
                $rule = (ref($rr) eq 'ARRAY' ? $rr->[$m->{variant}] : $rr) // '';
                $stem = $m->{stem};
                $matched_pattern_key = $m->{pkey};
                $matched_variant = $m->{variant};
                @deps = map { resolve_vpath($_, $dir) } @{$m->{deps}};
                print STDERR "Matched pattern rule '$m->{pkey}' variant $m->{variant} for target '$target' (stem='$stem')\n" if $ENV{SMAK_DEBUG};
            }
            }  # End of pattern rule fallback block
        }

        # make: a file no rule makes is made by .DEFAULT's recipe
        if (!@deps && !($rule && $rule =~ /\S/) && !$matched_pattern_key
            && !exists $fixed_deps{$key} && !exists $pseudo_deps{$key} && !is_declared_phony($target)
            && !-e ($target =~ m{^/} ? $target : "$dir/$target") && !-e resolve_vpath($target, $dir)) {
            my $def = default_recipe();
            $rule = $def if defined $def;
        }

        # Get order-only prerequisites (must be built before target but don't affect timestamps)
        # These are specified after | in makefile rules: target: deps | order-only-deps
        my @order_only_deps;
        if (exists $fixed_order_only{$key}) {
            push @order_only_deps, @{$fixed_order_only{$key}};
        }
        # Pattern rules: the order-only list belongs to the matched rule
        # (`%.o: | %/.`), stored under the pattern key, not the target's.
        my $oo_key = $matched_pattern_key && exists $pattern_order_only{$matched_pattern_key}
            ? $matched_pattern_key : $key;
        if (exists $pattern_order_only{$oo_key}) {
            my $oo_ref = $pattern_order_only{$oo_key};
            if (ref($oo_ref) eq 'ARRAY') {
                # Could be array of arrays (multiple variants) or flat array
                if (@$oo_ref && ref($oo_ref->[0]) eq 'ARRAY') {
                    my $v = $oo_key eq $key ? 0 : $matched_variant;
                    push @order_only_deps, @{$oo_ref->[$v] || $oo_ref->[0]};
                } else {
                    push @order_only_deps, @$oo_ref;
                }
            }
        }
        if (exists $pseudo_order_only{$key}) {
            push @order_only_deps, @{$pseudo_order_only{$key}};
        }
        # Expand % in order-only deps if we have a stem
        if ($stem && @order_only_deps) {
            @order_only_deps = map { my $d = $_; $d =~ s/%/$stem/g; $d } @order_only_deps;
        }
        @order_only_deps = grep { $_ ne '' } @order_only_deps;

        # Expand variables in order-only deps and split on whitespace
        my @expanded_order_only;
        for my $dep (@order_only_deps) {
            $dep = expand_dep_text($dep);
            # Split on whitespace in case variable expanded to multiple targets
            push @expanded_order_only, split /\s+/, $dep;
        }
        @order_only_deps = grep { $_ ne '' } @expanded_order_only;

        if (@order_only_deps && $ENV{SMAK_DEBUG}) {
            print STDERR "Target '$target' has order-only prerequisites: " . join(', ', @order_only_deps) . "\n";
        }

        # NOTE: Do NOT add order-only deps to @deps - they should be queued and checked
        # separately but NOT used for $< expansion (first prerequisite)

        # Expand variables in dependencies and split on whitespace
        # (Variables like $MV{PROGRAMS} may expand to multiple targets)
        my @expanded_deps;
        for my $dep (@deps) {
            $dep = expand_dep_text($dep);
            # Split on whitespace in case variable expanded to multiple targets
            push @expanded_deps, split /\s+/, $dep;
        }
        @deps = grep { $_ ne '' } @expanded_deps;

        # Filter out source control files from dependencies (prevents recursion)
        my @filtered_deps;
        for my $dep (@deps) {
            my $skip = 0;

            # Check for source control file extensions (,v)
            for my $ext (keys %source_control_extensions) {
                if ($dep =~ /\Q$ext\E/) {
                    print STDERR "Filtering source control dependency: $dep (contains $ext)\n" if $ENV{SMAK_DEBUG};
                    $skip = 1;
                    last;
                }
            }

            # Check for source control directory recursion (RCS/RCS/, SCCS/SCCS/, etc.)
            if (!$skip && has_source_control_recursion($dep)) {
                print STDERR "Filtering recursive source control dependency: $dep\n" if $ENV{SMAK_DEBUG};
                $skip = 1;
            }

            push @filtered_deps, $dep unless $skip;
        }
        @deps = @filtered_deps;

        # For composite targets (no rule but has deps), register them BEFORE queuing dependencies
        # This ensures they can be failed if a dependency fails during recursive queuing
        if (!($rule && $rule =~ /\S/) && @deps > 0) {
            my $target_path = $target =~ m{^/} ? $target : "$dir/$target";
            if (-e $target_path) {
                # File already exists, will mark complete after queuing deps
            } else {
                # Register composite target early so it can be failed by dependencies
                # Split each dep on whitespace first (variables like $MV{PROGRAMS} may expand to multiple targets)
                my @all_single_deps;
                for my $dep (@deps) {
                    push @all_single_deps, split /\s+/, $dep;
                }
                @all_single_deps = grep { /\S/ } @all_single_deps;
                # Apply prefix to deps for tracking
                my @full_single_deps = map { target_with_prefix($_, $prefix) } @all_single_deps;
                # Filter out deps that are already tracked as complete/failed
                # NOTE: Don't filter based on file existence - needs_rebuild check happens later
                my @pending_deps = grep {
                    my $dep = $_;
                    # Skip if already tracked as complete/failed in this session
                    # NOTE: Use expressions, not 'return' - return exits the subroutine!
                    !(exists $completed_targets{$dep} ||
                      exists $phony_ran_this_session{$dep} ||
                      exists $failed_targets{$dep})
                } @full_single_deps;
                if (@pending_deps) {
                    $in_progress{$full_target} = "pending";
                    $pending_composite{$full_target} = {
                        deps => \@pending_deps,
                        master_socket => $msocket,
                    };
                    print STDERR "Pre-registering composite target '$full_target' with " . scalar(@pending_deps) . " pending deps\n" if $ENV{SMAK_DEBUG};
                }
                # If no pending deps, continue to process - deps may still need building
            }
        }

        # Apply target-specific variables in ephemeral context
        # (propagates to prerequisites and rule expansion)
        my $tsv_saved = apply_target_specific_vars($target);

        # A missing intermediate file is not remade for a target that is
        # otherwise up to date (make deleted it after the last build)
        my %skip_intermediate;
        {
            my @missing = grep { !-e (m{^/} ? $_ : "$dir/$_") && is_intermediate_candidate($_) }
                          map { split ' ' } grep { defined } @deps;
            if (@missing && -e ($target =~ m{^/} ? $target : "$dir/$target") && !needs_rebuild($target)) {
                $skip_intermediate{$_} = 1 for @missing;
            }
        }

        # Recursively queue each dependency first
        for my $dep (@deps) {
            # (only while making prerequisites: the rule still applies to
            # this target's own needs_rebuild below)
            local $active_pattern_chain{$matched_pattern_key} = 1 if $matched_pattern_key;
            next if $dep =~ /^\.PHONY$/;
            next if $dep !~ /\S/;
            next if $dep =~ /^["']+$/;

            # Split on whitespace for multiple files in one dep
            for my $single_dep (split /\s+/, $dep) {
                next unless $single_dep =~ /\S/;
                next if $skip_intermediate{$single_dep};

                # Check if file exists (relative to working directory)
                my $dep_path = $single_dep =~ m{^/} ? $single_dep : "$dir/$single_dep";
                if (-e $dep_path && !exists $fixed_deps{"$makefile\t$single_dep"}
                    && !exists $pattern_deps{"$makefile\t$single_dep"}
                    && !exists $pseudo_deps{"$makefile\t$single_dep"}) {
                    # File exists with no explicit rule - check if a suffix/pattern rule could build it
                    # If so, we need to recurse to check needs_rebuild()
                    my $has_implicit_rule = 0;

                    # Check suffix rules
                    if ($single_dep =~ /^(.+)(\.[^.\/]+)$/) {
                        my ($base, $target_suffix) = ($1, $2);
                        for my $source_suffix (@suffixes) {
                            my $suffix_key = "$makefile\t$source_suffix\t$target_suffix";
                            if (exists $suffix_rule{$suffix_key}) {
                                my $source = "$base$source_suffix";
                                my $resolved_source = resolve_vpath($source, $dir);
                                if (-f $resolved_source || -f "$dir/$source") {
                                    $has_implicit_rule = 1;
                                    print STDERR "Dependency '$single_dep' has matching suffix rule $source_suffix$target_suffix\n" if $ENV{SMAK_DEBUG};
                                    last;
                                }
                            }
                        }
                    }

                    # Check pattern rules if no suffix rule found
                    if (!$has_implicit_rule && find_matching_patterns($single_dep)) {
                        $has_implicit_rule = 1;
                        print STDERR "Dependency '$single_dep' has matching pattern rule\n" if $ENV{SMAK_DEBUG};
                    }

                    # Only mark complete if no implicit rule - it's a pure source file
                    if (!$has_implicit_rule) {
                        my $full_dep = target_with_prefix($single_dep, $prefix);
                        $completed_targets{$full_dep} = 1;
                        print STDERR "Dependency '$full_dep' exists at '$dep_path', no rules, marking complete\n" if $ENV{SMAK_DEBUG};
                        next;
                    }
                    # Otherwise fall through to recurse and check needs_rebuild
                }

                # Check if this dependency is part of a compound target (multi-output rule)
                # If so, the compound target must be built first
                my $full_dep = target_with_prefix($single_dep, $prefix);
                if (exists $target_to_compound{$full_dep}) {
                    my $compound = $target_to_compound{$full_dep};
                    print STDERR "DEBUG: Dependency '$full_dep' is part of compound '$compound'\n" if $ENV{SMAK_DEBUG};
                    # Mark as waiting for compound (compound should already be queued)
                    if (!exists $in_progress{$full_dep}) {
                        $in_progress{$full_dep} = "compound:$compound";
                    }
                    next;  # Compound handles this target
                }

                # Recursively queue this dependency
		if ($depth > $recurse_limit) {
		    warn "Recursion queuing ${dir}:$single_dep\nTraceback - \n";
		    my $i = 0;
		    while ($i < $#recurse_log) {
			warn "\t ".$recurse_log[$i++]."\n";
		    }
		    restore_target_specific_vars($tsv_saved);
		    return;
		} else {
		    local $jm_needed_by = $target;
		    queue_target_recursive($single_dep, $dir, $msocket, $depth+1, $prefix);
		}
            }
        }

        # Also recursively queue order-only prerequisites
        # These must be built before the target but don't affect $< expansion
        for my $dep (@order_only_deps) {
            next if $dep =~ /^\.PHONY$/;
            next if $dep !~ /\S/;

            for my $single_dep (split /\s+/, $dep) {
                next unless $single_dep =~ /\S/;

                my $dep_path = $single_dep =~ m{^/} ? $single_dep : "$dir/$single_dep";
                if (-e $dep_path && !exists $fixed_deps{"$makefile\t$single_dep"}
                    && !exists $pattern_deps{"$makefile\t$single_dep"}
                    && !exists $pseudo_deps{"$makefile\t$single_dep"}) {
                    # Check for implicit rules (same logic as regular deps)
                    my $has_implicit_rule = 0;

                    # Check suffix rules
                    if ($single_dep =~ /^(.+)(\.[^.\/]+)$/) {
                        my ($base, $target_suffix) = ($1, $2);
                        for my $source_suffix (@suffixes) {
                            my $suffix_key = "$makefile\t$source_suffix\t$target_suffix";
                            if (exists $suffix_rule{$suffix_key}) {
                                my $source = "$base$source_suffix";
                                my $resolved_source = resolve_vpath($source, $dir);
                                if (-f $resolved_source || -f "$dir/$source") {
                                    $has_implicit_rule = 1;
                                    last;
                                }
                            }
                        }
                    }

                    # Check pattern rules
                    if (!$has_implicit_rule && find_matching_patterns($single_dep)) {
                        $has_implicit_rule = 1;
                    }

                    if (!$has_implicit_rule) {
                        my $full_dep = target_with_prefix($single_dep, $prefix);
                        $completed_targets{$full_dep} = 1;
                        print STDERR "Order-only dep '$full_dep' exists at '$dep_path', no rules, marking complete\n" if $ENV{SMAK_DEBUG};
                        next;
                    }
                }

                # Check if this order-only dep is part of a compound target
                my $full_dep = target_with_prefix($single_dep, $prefix);
                if (exists $target_to_compound{$full_dep}) {
                    my $compound = $target_to_compound{$full_dep};
                    print STDERR "DEBUG: Order-only dep '$full_dep' is part of compound '$compound'\n" if $ENV{SMAK_DEBUG};
                    if (!exists $in_progress{$full_dep}) {
                        $in_progress{$full_dep} = "compound:$compound";
                    }
                    next;
                }

                if ($depth > $recurse_limit) {
                    warn "Recursion queuing order-only ${dir}:$single_dep\n";
                    restore_target_specific_vars($tsv_saved);
                    return;
                } else {
                    local $jm_needed_by = $target;
                    queue_target_recursive($single_dep, $dir, $msocket, $depth+1, $prefix);
                }
            }
        }

        # Now queue this target if it has a command
        if ($rule && $rule =~ /\S/) {
            # Check if target is .PHONY
            my $is_phony = 0;
            my $phony_key = "$makefile\t.PHONY";
            if (exists $pseudo_deps{$phony_key}) {
                my @phony_targets = @{$pseudo_deps{$phony_key} || []};
                $is_phony = 1 if grep { $_ eq $target } @phony_targets;
            }
            # Auto-detect common phony targets
            if (!$is_phony && is_conventional_phony($target)) {
                $is_phony = 1;
            }

            # Check if target needs rebuilding (unless it's phony)
            my $needs_build = $is_phony;
            unless ($is_phony) {
                my $target_path = $target =~ m{^/} ? $target : "$dir/$target";
                unless (-e $target_path) {
                    # A target found through VPATH exists (out-of-tree build:
                    # `configure` in $(srcdir) must not be regenerated)
                    my $vp = resolve_vpath($target, $dir);
                    $target_path = $vp =~ m{^/} ? $vp : "$dir/$vp" if $vp ne $target;
                }
                if (-e $target_path) {
                    # Target exists - check if it needs rebuilding
                    $needs_build = needs_rebuild($target);
                    if ($needs_build) {
                        $stale_targets_cache{$full_target} = time();
                        warn "Target '$full_target' needs rebuilding\n" if $ENV{SMAK_DEBUG};
                    } else {
                        # Target is up-to-date
                        warn "Target '$target' is up-to-date, checking for missing intermediates...\n" if $ENV{SMAK_DEBUG};

                        # Check for missing intermediate dependencies
                        if ($rebuild_missing_intermediates) {
                            # Default behavior (match make): rebuild missing intermediates even if target is up-to-date
                            my $has_missing_intermediates = 0;

                            for my $dep (@deps) {
                                next if $dep =~ /^\.PHONY$/;
                                next if $dep !~ /\S/;

                                # Check if dependency file exists (relative to working directory)
                                my $dep_path = $dep =~ m{^/} ? $dep : "$dir/$dep";
                                if (!-e $dep_path) {
                                    # A dep present via VPATH is NOT missing (out-of-tree
                                    # build: configure/configure.ac live in $(srcdir) and
                                    # are found through VPATH). Without this, smak queued a
                                    # rebuild of `configure` and ran autoconf in the build
                                    # dir ("no input file"), aborting the build. Match make.
                                    my $vp = resolve_vpath($dep, $dir);
                                    next if $vp ne $dep && (-e $vp || -e "$dir/$vp");

                                    # Check if dependency has a rule (is an intermediate, not a source file)
                                    my $dep_key = "$makefile\t$dep";
                                    my $has_rule = exists $fixed_rule{$dep_key} || exists $pattern_rule{$dep_key};

                                    if ($has_rule) {
                                        warn "$MKP: Rebuilding missing intermediate '$dep' (even though '$target' is up-to-date)\n";
                                        $has_missing_intermediates = 1;
                                        # Queue the missing intermediate for building
                                        queue_target_recursive($dep, $dir, $msocket, $depth + 1, $prefix);
                                    }
                                }
                            }

                            # A remade prerequisite makes the target out of date (make):
                            # queue it below, after the intermediates. Marking it
                            # "pending" and returning left nothing to build it, and
                            # whatever needed it waited for ever (Verilator's
                            # Vtop__ALL.a with its __ALL.o deleted: "Deadlock
                            # detected ... nothing running").
                            if ($has_missing_intermediates) {
                                $needs_build = 1;
                                $stale_targets_cache{$full_target} = time();
                            }
                        } else {
                            # Optimized behavior: notify about missing intermediates but don't rebuild
                            for my $dep (@deps) {
                                next if $dep =~ /^\.PHONY$/;
                                next if $dep !~ /\S/;

                                my $dep_path = $dep =~ m{^/} ? $dep : "$dir/$dep";
                                if (!-e $dep_path) {
                                    my $dep_key = "$makefile\t$dep";
                                    my $has_rule = exists $fixed_rule{$dep_key} || exists $pattern_rule{$dep_key};

                                    if ($has_rule) {
                                        warn "$MKP: Note: intermediate '$dep' is missing but not rebuilt (target '$target' up-to-date, sources unchanged)\n";
                                    }
                                }
                            }
                        }

                        # Mark target as complete and done
                        unless ($needs_build) {
                            $completed_targets{$full_target} = 1;
                            $in_progress{$full_target} = "done";
                            warn "Target '$full_target' is up-to-date, skipping\n" if $ENV{SMAK_DEBUG};
                            delete $stale_targets_cache{$full_target} if exists $stale_targets_cache{$full_target};
                            restore_target_specific_vars($tsv_saved);
                            return;
                        }
                    }
                } else {
                    # Target doesn't exist - needs building
                    $needs_build = 1;
                    $stale_targets_cache{$full_target} = time();
                    warn "Target '$full_target' doesn't exist, needs building\n" if $ENV{SMAK_DEBUG};
                }
            }

            # Expand $* with stem if we matched a pattern rule
            if ($stem) {
                $rule =~ s/\$\*/$stem/g;
            }

            # Check if any command line has @ prefix (silent mode)
            # In parallel mode we join commands, so if ANY line has @, we suppress
            # printing the entire combined command to avoid exposing @ prefixed lines
            my $any_silent = 0;
            for my $line (split /\n/, $rule) {
                next unless $line =~ /\S/;  # Skip empty lines
                my $trimmed = $line;
                $trimmed =~ s/^\s+//;  # Remove leading whitespace
                if ($trimmed =~ /^[+-]*@/) {
                    $any_silent = 1;
                    last;
                }
            }

            # Expand variables FIRST, then process command prefixes
            # (so $(AM_V_at)-rm becomes -rm which then gets processed)
            my $expanded_rule = expand_job_command($rule, $target, \@deps, $dir, \@order_only_deps);

            # Preprocess automake suffix rules to expand $depbase BEFORE command splitting
            # This ensures shell variable $depbase is replaced with actual path so workers
            # don't need the shell variable context from the depbase=`...` assignment
            # Skip in --no-builtins mode (e.g., -n dry-run) to keep commands matching make -n output
            if (!$no_builtins && $expanded_rule =~ /depbase=`[^`]+`.*?\$\$?depbase/) {
                $expanded_rule = preprocess_automake_suffix_rule($expanded_rule, $target);
                print STDERR "DEBUG: After automake preprocessing:\n$expanded_rule\n" if $ENV{SMAK_DEBUG};
            }

            my $processed_rule = process_command($expanded_rule);
            # What make echoes: each line not starting with @, prefixes dropped
            # (process_command joins the lines and drops that information).
            # make -n prints every line, @-lines too.
            my @echo_lines = $dry_run_mode
                ? map { (my $l = $_) =~ s/^\s*[@+-]+//; $l } grep { /\S/ } split /\n/, $expanded_rule
                : is_silent_target($target) ? () :
                map { (my $l = $_) =~ s/^\s*[+-]+//; $l }
                grep { /\S/ && !/^\s*[+-]*@/ } split /\n/, $expanded_rule;

            # Assert no unexpanded variables remain after expansion
            assert_no_unexpanded_vars($processed_rule, $target, 'queue');

            # Handle multi-output pattern rules (e.g., parse%cc parse%h: parse%y)
            # Create a compound pseudo-target (e.g., "parse.cc&parse.h") that holds the build command.
            # Individual targets depend on the compound target.
            my @sibling_targets;
            my $compound_target;
            if ($matched_pattern_key) {
                # matched_pattern_key should be set when we matched a pattern rule
                # Extract just the pattern part (after the tab)
                my ($mf_part, $pattern_part) = split(/\t/, $matched_pattern_key, 2);
                my $target_key = "$makefile\t$pattern_part";
                if (exists $multi_output_siblings{$target_key}) {
                    # This target is part of a multi-output group
                    # Expand all sibling patterns with the current stem
                    @sibling_targets = map { my $s = $_; $s =~ s/%/$stem/g; $s } @{$multi_output_siblings{$target_key}};
                    warn "DEBUG: Multi-output target '$target' has siblings: @sibling_targets\n" if $ENV{SMAK_DEBUG};

                    # Create compound target name from all siblings (sorted for consistency)
                    my @full_siblings = map { target_with_prefix($_, $prefix) } sort @sibling_targets;
                    $compound_target = join('&', @full_siblings);

                    # Register each sibling in target_to_compound map
                    # This allows dependencies on any sibling to find the compound target
                    for my $sibling (@full_siblings) {
                        $target_to_compound{$sibling} = $compound_target;
                        print STDERR "DEBUG: Registered '$sibling' -> compound '$compound_target'\n" if $ENV{SMAK_DEBUG};
                    }

                    # Check if compound target is already queued or in progress
                    if (exists $in_progress{$compound_target}) {
                        my $status = $in_progress{$compound_target};
                        if ($status eq "done") {
                            # Compound already completed - mark this individual target as done
                            $completed_targets{$full_target} = 1;
                            $in_progress{$full_target} = "done";
                            warn "DEBUG: Target '$full_target' already built via compound '$compound_target'\n" if $ENV{SMAK_DEBUG};
                            restore_target_specific_vars($tsv_saved);
                            return;
                        } else {
                            # Compound is building - mark this target as depending on it
                            $in_progress{$full_target} = "compound:$compound_target";
                            warn "DEBUG: Target '$full_target' waiting for compound '$compound_target'\n" if $ENV{SMAK_DEBUG};
                            restore_target_specific_vars($tsv_saved);
                            return;
                        }
                    }

                    # Use compound target for the job instead of individual target
                    # Note: Individual sibling placeholders are queued after the compound job is added
                    $full_target = $compound_target;
                }
            }

            # Compute layer based on dependencies AND order-only deps (all queued recursively)
            # Order-only deps must also be considered since target can't run until they exist
            my $layer = compute_target_layer([@deps, @order_only_deps]);

            # Sanity check: ensure layer is higher than all order-only deps
            # (order-only deps must complete before this target can run)
            for my $oo_dep (@order_only_deps) {
                next unless defined $oo_dep && $oo_dep =~ /\S/;
                for my $single_oo (split /\s+/, $oo_dep) {
                    next unless $single_oo =~ /\S/;
                    if (exists $target_layer{$single_oo} && $target_layer{$single_oo} >= $layer) {
                        my $new_layer = $target_layer{$single_oo} + 1;
                        print STDERR "DEBUG: Bumping layer for '$target' from $layer to $new_layer (order-only dep '$single_oo' is in layer $target_layer{$single_oo})\n" if $ENV{SMAK_DEBUG};
                        $layer = $new_layer;
                    }
                }
            }

            # Split command into external parts and trailing builtins for efficient execution
            my ($external_parts, $trailing_builtins) = split_command_parts($processed_rule);

            # Extract implicit directory dependencies from the command
            # e.g., "mv foo.d dep/foo.d" implies a dependency on "dep" if it has a build rule
            my @implicit_dir_deps = extract_directory_deps($processed_rule, $makefile);
            if (@implicit_dir_deps) {
                print STDERR "DEBUG: Found implicit directory deps for '$target': @implicit_dir_deps\n" if $ENV{SMAK_DEBUG};
                for my $dir_dep (@implicit_dir_deps) {
                    # Queue the directory target if not already handled
                    my $full_dir_dep = target_with_prefix($dir_dep, $prefix);
                    unless (is_target_pending($full_dir_dep) || exists $completed_targets{$full_dir_dep}) {
                        queue_target_recursive($dir_dep, $dir, $msocket, $depth + 1, $prefix);
                    }
                    # Add as order-only dependency (for layer computation)
                    push @order_only_deps, $dir_dep unless grep { $_ eq $dir_dep } @order_only_deps;
                }
                # Recompute layer since we added dependencies
                $layer = compute_target_layer([@deps, @order_only_deps]);
            }

            my $job = {
                target => $full_target,  # Use full path from project root
                dir => '.',  # Verification base (target has full path from project root)
                exec_dir => $dir,  # Where worker should cd to execute command
                command => $processed_rule,  # Keep original for display
                external_commands => $external_parts,  # Commands needing external execution
                trailing_builtins => $trailing_builtins,  # Builtins to run after externals
                silent => $any_silent,  # Track if any command has @ prefix
                echo => \@echo_lines,  # Recipe lines to print when the job runs
                siblings => [map { target_with_prefix($_, $prefix) } @sibling_targets],  # Track siblings with full paths
                layer => $layer,  # Store layer for reference
                deps => [map { target_with_prefix($_, $prefix) } @deps],  # Store deps for dispatch lookup (compound targets)
                order_only_deps => [map { target_with_prefix($_, $prefix) } @order_only_deps],  # Store order-only deps
                recheck_after_deps => ($rebuild_via_deps{$target} && !$is_phony) ? 1 : 0,
                env => recipe_env(),  # target-specific exported values
                # where the recipe's lines are, for "[FILE:LINE: target] Error N"
                locs => (($fixed_rule{$key} // "\0") eq $rule ? $rule_locs{$key} : undef)
                        // $recipe_locs_by_text{$rule},
            };
            # An intermediate file made by this build is deleted when it ends
            if ($depth > 0 && !$dry_run_mode && !-e ($target =~ m{^/} ? $target : "$dir/$target")
                && is_intermediate_candidate($target)) {
                $intermediate_jobs{$full_target} = [($target =~ m{^/} ? $target : "$dir/$target"), $target, $dir];
            }
            add_job_to_layer($job, $layer);
            $in_progress{$full_target} = "queued";

            # For multi-output pattern rules: queue placeholder jobs for individual targets in layer N+1
            # These placeholders depend on the compound target and should be marked done when compound completes.
            # If a placeholder ever executes, it's a bug - compound completion should have marked it done first.
            if ($compound_target && @sibling_targets > 1) {
                # Set default post-build hook for compound target: verify all siblings were created
                (my $siblings = $compound_target) =~ s/&/ /g;
                $post_build{$compound_target} = "check-siblings $siblings";
                warn "DEBUG: Set post_build for '$compound_target': $post_build{$compound_target}\n" if $ENV{SMAK_DEBUG};
                my $placeholder_layer = $layer + 1;
                for my $sibling (@sibling_targets) {
                    my $full_sibling = target_with_prefix($sibling, $prefix);
                    my $placeholder_job = {
                        target => $full_sibling,
                        dir => '.',  # Verification base
                        exec_dir => $dir,  # Worker chdir
                        command => "echo 'ASSERTION FAILED: Placeholder for $full_sibling should have been marked done by compound $compound_target' >&2 && exit 1",
                        external_commands => ["echo 'ASSERTION FAILED: Placeholder for $full_sibling should have been marked done by compound $compound_target' >&2 && exit 1"],
                        trailing_builtins => [],
                        silent => 0,
                        siblings => [],
                        layer => $placeholder_layer,
                        deps => [$compound_target],
                        order_only_deps => [],
                        is_compound_placeholder => 1,
                        compound_parent => $compound_target,
                    };
                    add_job_to_layer($placeholder_job, $placeholder_layer);
                    $in_progress{$full_sibling} = "queued";
                    print STDERR "DEBUG: Queued placeholder for '$full_sibling' in layer $placeholder_layer (depends on compound '$compound_target')\n" if $ENV{SMAK_DEBUG};
                }
            } elsif (@sibling_targets > 0) {
                # Non-compound case: mark siblings as depending on this target
                for my $sibling (@sibling_targets) {
                    my $full_sibling = target_with_prefix($sibling, $prefix);
                    if ($full_sibling ne $full_target) {
                        $in_progress{$full_sibling} = "sibling:$full_target";
                    }
                }
            }
            vprint "Queued target: $full_target" . (@sibling_targets > 1 ? " (with siblings: " . join(", ", grep { $_ ne $target } @sibling_targets) . ")" : "") . "\n";
        } elsif (@deps > 0) {
            # Composite target or target with dependencies but no rule
            if ($ENV{SMAK_DEBUG}) {
                print STDERR "Target '$full_target' has " . scalar(@deps) . " dependencies but no rule\n";
                print STDERR "  Dependencies: " . join(", ", @deps) . "\n";
            }
            # If file exists (relative to working directory), consider it satisfied
            my $target_path = $target =~ m{^/} ? $target : "$dir/$target";
            if (-e $target_path) {
                $completed_targets{$full_target} = 1;
                $in_progress{$full_target} = "done";
                print STDERR "Target '$full_target' exists at '$target_path', marking complete (no rule found)\n" if $ENV{SMAK_DEBUG};
            } else {
                # Update or finalize composite target registration
                # Check if any dependencies failed during recursive queuing
                my @full_deps = map { target_with_prefix($_, $prefix) } @deps;
                my @failed_deps = grep { exists $failed_targets{$_} } @full_deps;
                if (@failed_deps) {
                    # One or more dependencies failed - this should have been caught already
                    # but handle it here as a safety net
                    if (exists $pending_composite{$full_target}) {
                        delete $pending_composite{$full_target};
                    }
                    $in_progress{$full_target} = "failed";
                    $failed_targets{$full_target} = $failed_targets{$failed_deps[0]};
                    print STDERR "Composite target '$full_target' FAILED due to failed dependency '$failed_deps[0]'\n" if $ENV{SMAK_DEBUG};
                    if ($msocket && defined fileno($msocket)) {
                        jm_not_remade($full_target, $msocket);
                        print $msocket "JOB_COMPLETE $full_target $failed_targets{$full_target}\n";
                    }
                    check_child_completion($full_target, $failed_targets{$failed_deps[0]});
		    reprompt();
                } else {
                    # Split each dep on whitespace first (variables may expand to multiple targets)
                    my @all_single_deps;
                    for my $dep (@deps) {
                        push @all_single_deps, split /\s+/, $dep;
                    }
                    @all_single_deps = grep { /\S/ } @all_single_deps;
                    # Apply prefix to deps for tracking
                    my @full_single_deps = map { target_with_prefix($_, $prefix) } @all_single_deps;
                    my @pending_deps = grep { !exists $completed_targets{$_} && !exists $phony_ran_this_session{$_} } @full_single_deps;
                    if (@pending_deps) {
                        # Update the composite target (may have been pre-registered)
                        $in_progress{$full_target} = "pending";
                        $pending_composite{$full_target} = {
                            deps => \@pending_deps,
                            master_socket => $msocket,
                        };
                        vprint "Composite target $full_target waiting for " . scalar(@pending_deps) . " dependencies\n";
                        print STDERR "  Pending: " . join(", ", @pending_deps) . "\n" if $ENV{SMAK_DEBUG};
                    } else {
                        # All deps already complete
                        if (exists $pending_composite{$full_target}) {
                            delete $pending_composite{$full_target};
                        }
                        $completed_targets{$full_target} = 1;
                        $in_progress{$full_target} = "done";
                        print $msocket "JOB_COMPLETE $full_target 0\n" if $msocket;
                    }
                }
            }
        } else {
            # No command and no deps - check if file exists
            my $target_path = $target =~ m{^/} ? $target : "$dir/$target";
            if (-e $target_path) {
                $completed_targets{$full_target} = 1;
                $in_progress{$full_target} = "done";
                print STDERR "Target '$full_target' exists at '$target_path', marking complete (no rule or deps)\n" if $ENV{SMAK_DEBUG};
            } elsif ($depth > 0 && !exists $fixed_deps{"$makefile\t$target"}
                     && !exists $fixed_rule{"$makefile\t$target"} && !is_declared_phony($target)
                     && !-e resolve_vpath($target, $dir)) {
                # make: no rule, no file: it cannot be made
                jm_unmakeable($full_target, $target);
            } else {
                # A target of the makefile with no prerequisites and no recipe
                $completed_targets{$full_target} = 1;
                $in_progress{$full_target} = "done";
                print STDERR "No rule for target '$full_target', assuming it exists\n" if $ENV{SMAK_DEBUG};
            }
        }

        # Restore %MV after target-specific variable context
        restore_target_specific_vars($tsv_saved);
    }

    our ($last_queued, $last_running, $last_ready) = (0, 0, 0);
    our ($max_exit_code, $idle_sent) = (0, 1);  # Start with idle_sent=1 to prevent IDLE before any work is submitted
    our ($jobs_submitted, $jobs_completed) = (0, 0);  # Simple job counting for completion detection

    # Maps a child-submitted target to its siblings (other targets produced by the same command)
    our %child_target_siblings;

    # Helper: check if a completed/failed target belongs to a child smak relay
    # and update child tracking. Sends CHILD_COMPLETE when all child jobs are done.
    sub check_child_completion {
        my ($target, $exit_code) = @_;
        $exit_code //= 0;

        my $child_sock = $target_to_child{$target};
        return unless $child_sock;

        # Remove this target from child's tracking
        delete $child_job_targets{$child_sock}{$target};
        delete $target_to_child{$target};

        # Also complete any siblings produced by this command
        if (exists $child_target_siblings{$target}) {
            for my $sib (@{$child_target_siblings{$target}}) {
                delete $child_job_targets{$child_sock}{$sib};
                delete $target_to_child{$sib};
                $completed_targets{$sib} = 1;
                $in_progress{$sib} = "done";
                print STDERR "Sibling '$sib' completed via '$target'\n" if $ENV{SMAK_DEBUG};
            }
            delete $child_target_siblings{$target};
        }

        # Track max exit code for this child
        if ($exit_code > 0) {
            $child_exit_codes{$child_sock} = $exit_code
                if !$child_exit_codes{$child_sock} || $exit_code > $child_exit_codes{$child_sock};
        }

        # Check if all child's jobs are done AND child has finished submitting (CHILD_DONE received)
        # Without the CHILD_DONE check, we'd race: a fast worker could complete the first job
        # before the remaining SUBMIT_JOBs are read from the socket, causing premature CHILD_COMPLETE.
        if (!keys %{$child_job_targets{$child_sock}} && $child_all_submitted{$child_sock}) {
            my $child_exit = $child_exit_codes{$child_sock} || 0;
            print STDERR "All child jobs complete, sending CHILD_COMPLETE $child_exit\n" if $ENV{SMAK_DEBUG};
            child_last_output($child_sock);
            if (defined fileno($child_sock)) {
                print $child_sock "CHILD_COMPLETE $child_exit\n";
                $child_sock->flush();
            }
            $select->remove($child_sock);
            @child_sockets = grep { $_ != $child_sock } @child_sockets;
            delete $child_job_targets{$child_sock};
            delete $child_exit_codes{$child_sock};
            delete $child_all_submitted{$child_sock};
            close($child_sock);
        }
    }

    # Send CHILD_COMPLETE with error to all pending child relays.
    # Called when stop_requested is set and the job queue is cleared,
    # to prevent child relays from hanging forever waiting for completion.
    sub fail_all_child_relays {
        my ($exit_code) = @_;
        $exit_code //= 1;

        for my $child_sock (@child_sockets) {
            next unless defined fileno($child_sock);
            # Send CHILD_COMPLETE with error so the child relay can exit
            child_last_output($child_sock);
            print $child_sock "CHILD_COMPLETE $exit_code\n";
            $child_sock->flush();
            $select->remove($child_sock);
            close($child_sock);
        }
        # Clean up all child tracking
        %child_job_targets = ();
        %child_exit_codes = ();
        %child_all_submitted = ();
        %target_to_child = ();
        %child_target_siblings = ();
        @child_sockets = ();
    }

    # Helper function to check if all work is done and send IDLE if so
    sub check_and_send_idle {
        my ($context) = @_;
        $context //= "unknown";

        # Check pending_composite deps - some may have appeared as files (side effects of other builds)
        # Also fail composites whose dependencies have failed
        my $pc_count = scalar(keys %pending_composite);
        print STDERR "CHECK-IDLE[$context]: pending_composite has $pc_count entries\n" if $ENV{SMAK_IDLE_DEBUG};
        # An existing file still queued or running for a rebuild is not done
        # (server mode: `prog` from the previous build satisfied `all` while
        # its relink was still queued, so the client reported success early)
        my %unfinished;
        if (%pending_composite) {
            for my $t ((map { $_->{target} } @job_queue), (map { $_->{target} } values %running_jobs)) {
                next unless defined $t;
                $unfinished{$t} = 1;
                (my $base = $t) =~ s{.*/}{};
                $unfinished{$base} = 1;
            }
        }
        for my $comp_target (keys %pending_composite) {
            my $comp = $pending_composite{$comp_target};
            my @remaining_deps;
            my $has_failed_dep = 0;
            my $failed_exit_code = 1;
            for my $dep (@{$comp->{deps}}) {
                # Check if dep has failed
                if (exists $failed_targets{$dep}) {
                    $has_failed_dep = 1;
                    $failed_exit_code = $failed_targets{$dep} if $failed_targets{$dep} > $failed_exit_code;
                    print STDERR "IDLE-DEP-FAILED: '$dep' failed\n" if $ENV{SMAK_IDLE_DEBUG};
                }
                # Check if dep file now exists (job-master runs in project root)
                elsif (exists $completed_targets{$dep} || (-e $dep && !$unfinished{$dep})) {
                    print STDERR "IDLE-DEP-CLEAR: '$dep' satisfied\n" if $ENV{SMAK_IDLE_DEBUG};
                } else {
                    push @remaining_deps, $dep;
                }
            }

            # If any dependency failed, fail this composite target
            if ($has_failed_dep) {
                print STDERR "IDLE-COMPOSITE-FAILED: '$comp_target' has failed dependencies\n" if $ENV{SMAK_IDLE_DEBUG};
                $in_progress{$comp_target} = "failed";
                $failed_targets{$comp_target} = $failed_exit_code;
                if ($comp->{master_socket} && defined fileno($comp->{master_socket})) {
                    print {$comp->{master_socket}} "JOB_COMPLETE $comp_target $failed_exit_code\n";
                }
                check_child_completion($comp_target, $failed_exit_code);
                delete $pending_composite{$comp_target};
                next;
            }

            if (@remaining_deps < @{$comp->{deps}}) {
                # Some deps were cleared
                $comp->{deps} = \@remaining_deps;
            }

            # If all deps satisfied, mark composite as done
            if (@remaining_deps == 0) {
                print STDERR "IDLE-COMPOSITE-DONE: '$comp_target' complete\n" if $ENV{SMAK_IDLE_DEBUG};
                $completed_targets{$comp_target} = 1;
                $in_progress{$comp_target} = "done";
                if ($comp->{master_socket} && defined fileno($comp->{master_socket})) {
                    print {$comp->{master_socket}} "JOB_COMPLETE $comp_target 0\n";
                }
                delete $pending_composite{$comp_target};
            }
        }

        # Count busy workers (not ready = currently executing a job)
        my $busy_workers = 0;
        my $total_workers = scalar(@workers);
        for my $w (@workers) {
            $busy_workers++ unless $worker_status{$w}{ready};
        }
        my $queued = scalar(@job_queue);
        my $pending = scalar(keys %pending_composite);
        my $running = scalar(keys %running_jobs);
        my $builtin_forks = scalar(keys %builtin_fork_pipes);

        # Debug output when SMAK_DEBUG is enabled
        if ($ENV{SMAK_DEBUG}) {
            print STDERR "IDLE-CHECK[$context]: workers=$total_workers busy=$busy_workers queued=$queued running=$running pending=$pending builtin_forks=$builtin_forks\n";
        }

        # All done when: no busy workers, no jobs queued, no running jobs, no pending composites,
        # no builtin forks, no active child relays
        my $children = scalar(@child_sockets);
        my $all_done = ($busy_workers == 0 && $queued == 0 && $running == 0 && $pending == 0
                        && $builtin_forks == 0 && $children == 0);

        # Debug: if we have idle workers but work isn't done, show what's blocking
        # (Skip when builtin forks are running - that's expected wait time, not a stuck state)
        # (diagnostic only: this state is also passed through normally, e.g.
        # right after a multi-output job completes)
        if ($ENV{SMAK_DEBUG} && $busy_workers == 0 && !$all_done && $builtin_forks == 0 && $context =~ /IDLE/) {
            print STDERR "IDLE-BLOCK: queued=$queued running=$running pending=$pending\n";
            if ($pending > 0) {
                for my $comp_target (keys %pending_composite) {
                    my $comp = $pending_composite{$comp_target};
                    my $dep_count = scalar(@{$comp->{deps}});
                    print STDERR "  Pending: $comp_target ($dep_count deps remaining)\n";
                    if ($dep_count > 0 && $dep_count <= 5) {
                        print STDERR "    Deps: " . join(", ", @{$comp->{deps}}) . "\n";
                    }
                }
            }
        }

        if ($all_done && !$idle_sent && $master_socket) {
            # Persist learned orderings for next build
            save_learned_orderings() if %learned_dep_orderings;

            my $final_exit = $max_exit_code;
            if (!$final_exit && keys(%failed_targets)) {
                for my $t (keys %failed_targets) {
                    $final_exit = $failed_targets{$t} if $failed_targets{$t} > $final_exit;
                }
                $final_exit ||= 1;
            }
            my $idle_time = Time::HiRes::time();
            remove_intermediate_jobs($master_socket);   # make deletes them at its end
            print $master_socket "IDLE $final_exit $idle_time\n";
            $master_socket->flush();
            $idle_sent = 1;
            print STDERR "DEBUG: Sent IDLE from $context - busy=$busy_workers, queued=$queued, pending=$pending\n" if $ENV{SMAK_DEBUG};
            return 1;  # Sent IDLE
        }
        return 0;  # Did not send IDLE
    }

    sub check_queue_state {
        my ($label) = @_;

        my $ready_workers = 0;
        for my $w (@workers) {
            $ready_workers++ if $worker_status{$w}{ready};
        }

        my $queued = scalar(@job_queue);
        my $running = scalar(keys %running_jobs);

        # Check if state changed (use // 0 to handle uninitialized case on first call)
        my $changed = ($queued != ($last_queued // 0) || $running != ($last_running // 0) || $ready_workers != ($last_ready // 0));

        if ($changed) {
            $last_queued = $queued;
            $last_running = $running;
            $last_ready = $ready_workers;

            # Clear spinner before printing status (skip in dry-run mode)
            print STDERR "\r  \r" unless $dry_run_mode || !-t STDERR;

            if (scalar(@workers) != $ready_workers || $queued || $running) {
                vprint $stomp_prompt,
                    "Queue: $queued queued, $ready_workers/" . scalar(@workers) . " ready, $running running";

                # Show running targets (up to 5)
                if ($running) {
                    my @running_names;
                    for my $task_id (keys %running_jobs) {
                        my $job = $running_jobs{$task_id};
                        my $display_name = $job->{target};

                        # Try to extract output filename from command (look for -o argument)
                        my $cmd = $job->{command};
                        if ($cmd =~ /-o\s+(\S+)/) {
                            my $output = $1;
                            $output =~ s{.*/}{};
                            $display_name = $output if $output;
                        } elsif ($job->{target} =~ /\.(o|a|so|exe|out)$/) {
                            $display_name = $job->{target};
                        }
                        push @running_names, $display_name;
                    }

                    @running_names = sort @running_names;
                    if (@running_names <= 5) {
                        vprint " (" . join(", ", @running_names) . ")";
                    } else {
                        vprint " (" . join(", ", @running_names[0..4]) . ", +" . (@running_names - 5) . ")";
                    }
                }
                vprint "\n";
            }
        } else {
            # No change - show spinning wheel for activity indicator
            # Skip spinner in dry-run mode, debug mode, or when STDERR is not a terminal
            if (($queued || $running) && !$dry_run_mode && !$ENV{SMAK_DEBUG} && -t STDERR) {
                print STDERR "\r" . $wheel_chars[$wheel_pos] . " ";
                STDERR->flush();  # Ensure spinner updates immediately
                $wheel_pos = ($wheel_pos + 1) % scalar(@wheel_chars);
            }
        }

	# Deadlock detection - queued work, available workers, but nothing running
	# Only check during intermittent checks (not at startup/dispatch where nothing running is normal)
	# Skip in dry-run mode where missing files can cause false positives
	# Skip if builtin fork children are running (they handle recursive makes asynchronously)
	if ($label =~ /intermittent/ && !$dry_run_mode) {
	    if (scalar(@job_queue) > 0 && $ready_workers > 0 && scalar(keys %running_jobs) == 0
	        && scalar(keys %builtin_fork_pipes) == 0 && scalar(@child_sockets) == 0) {
	        # Potential deadlock - try to fail jobs whose dependencies have failed
	        my $failed_count = 0;
	        my @remaining_jobs;
	        for my $job (@job_queue) {
	            my $target = $job->{target};
	            my $failed_dep = has_failed_dependency($target);
	            if (defined $failed_dep) {
	                print STDERR "Job '$target' FAILED: dependency '$failed_dep' failed\n" if $ENV{SMAK_DEBUG};
	                jm_not_remade($target);
	                $in_progress{$target} = "failed";
	                $failed_targets{$target} = $failed_targets{$failed_dep} || 1;
	                fail_dependent_composite_targets($target, $failed_targets{$target});
	                check_child_completion($target, $failed_targets{$target});
	                $failed_count++;
	            } else {
	                push @remaining_jobs, $job;
	            }
	        }
	        @job_queue = @remaining_jobs;

	        # If we failed some jobs, report it
	        if ($failed_count > 0) {
	            vprint "Deadlock recovery: failed $failed_count jobs with failed dependencies\n";
	        }

	        # Check if we need to advance the dispatch layer
	        # This handles the case where all jobs in current layer are done but
	        # jobs exist in higher layers (e.g., from recursive subdirectory processing)
	        if (@job_queue > 0) {
	            # Find next layer with jobs using @job_layers
	            for my $next_layer ($current_dispatch_layer + 1 .. $#job_layers) {
	                if ($job_layers[$next_layer] && @{$job_layers[$next_layer]} > 0) {
	                    vprint "Advancing dispatch layer from $current_dispatch_layer to $next_layer (deadlock recovery)\n";
	                    $current_dispatch_layer = $next_layer;
	                    last;
	                }
	            }
	        }

	        # Always try to dispatch before concluding deadlock
	        # This handles the race condition where workers just became ready
	        if (@job_queue > 0) {
	            dispatch_jobs();
	        }

	        # Recount ready workers after dispatch attempt
	        $ready_workers = 0;
	        for my $w (@workers) {
	            $ready_workers++ if $worker_status{$w}{ready};
	        }

	        # If still stuck with jobs, that's a real deadlock
	        # But first: fail any deferred jobs whose deps will never appear
	        if (%deferred_deps && scalar(keys %running_jobs) == 0
	            && scalar(keys %builtin_fork_pipes) == 0 && scalar(@child_sockets) == 0) {
	            for my $dt (keys %deferred_deps) {
	                my $dep = $deferred_deps{$dt}{dep};
	                print STDERR "Deferred job '$dt' FAILED: dependency '$dep' was never produced\n";
	                $in_progress{$dt} = "failed";
	                $failed_targets{$dt} = 1;
	                fail_dependent_composite_targets($dt, 1);
	                check_child_completion($dt, 1);
	                @job_queue = grep { $_->{target} ne $dt } @job_queue;
	            }
	            %deferred_deps = ();
	        }
	        if (@job_queue > 0 && $ready_workers > 0 && scalar(keys %running_jobs) == 0
	            && scalar(keys %builtin_fork_pipes) == 0 && scalar(@child_sockets) == 0) {
	            # Before failing, dump diagnostic info
	            warn "Deadlock diagnostic:\n";
	            warn "  current_dispatch_layer=$current_dispatch_layer, max_dispatch_layer=$max_dispatch_layer\n";
	            warn "  Job queue (" . scalar(@job_queue) . " jobs):\n";
	            for my $i (0 .. ($#job_queue < 5 ? $#job_queue : 4)) {
	                my $job = $job_queue[$i];
	                warn "    [$i] $job->{target} (layer " . ($job->{layer} // 0) . ")\n";
	            }
	            warn "    ...\n" if @job_queue > 5;

	            assert_or_die(0,
	                "Deadlock detected in $label: " . scalar(@job_queue) . " jobs queued, " .
	                "$ready_workers workers ready, but nothing running. " .
	                "First queued job: " . ($job_queue[0] ? $job_queue[0]{target} : "unknown")
	            );
	        }
	    }
	}
    }

    # Check if a target can be built (has a rule or exists as a source file)
    sub can_build_target {
        my ($target, $target_dir) = @_;
        $target_dir //= '.';

        # Check if already in progress or queued (for targets from subdirectory expansion)
        return 1 if exists $in_progress{$target};
        return 1 if exists $target_layer{$target};

        # Check if target is part of a compound target that's queued
        # e.g., if we're looking for "vhdlpp/parse.cc", check if "vhdlpp/parse.cc&parse.h" exists
        for my $queued_target (keys %target_layer) {
            if ($queued_target =~ /&/) {
                my @parts = split /&/, $queued_target;
                return 1 if grep { $_ eq $target } @parts;
            }
        }

        # Check if file exists as-is first (for root-relative paths like ivlpp/main.c)
        if (-e $target) {
            return 1;
        }

        # Check if file exists in target_dir subdirectory
        my $target_path = $target =~ m{^/} ? $target : "$target_dir/$target";
        if (-e $target_path) {
            return 1;
        }

        # Check vpath directories
        my $resolved = resolve_vpath($target, $target_dir);
        if ($resolved ne $target) {
            # vpath found the file
            my $resolved_path = $resolved =~ m{^/} ? $resolved : "$target_dir/$resolved";
            return 1 if -e $resolved_path;
        }

        # Check if target has a fixed rule
        my $key = "$makefile\t$target";
        return 1 if exists $fixed_rule{$key};
        return 1 if exists $pattern_rule{$key};
        return 1 if exists $pseudo_rule{$key};

        # Check if target matches any pattern rule
        return 1 if find_matching_patterns($target);

        return 0;  # Cannot build this target
    }

    # Check if a dependency might be produced by in-flight or queued work.
    # Returns true if we should defer rather than fail.
    sub might_be_produced {
        my ($dep) = @_;

        # 1. Active child relays still submitting — more jobs may arrive
        for my $cs (@child_sockets) {
            return 1 unless $child_all_submitted{$cs};
        }

        # 2. Builtin forks in flight — recursive make forks that will spawn child relays
        return 1 if keys %builtin_fork_pipes;

        # 3. Dep matches a queued or running job's target
        for my $qj (@job_queue) {
            return 1 if $qj->{target} eq $dep;
        }
        for my $task_id (keys %running_jobs) {
            return 1 if $running_jobs{$task_id}{target} eq $dep;
        }

        # 4. Dep is in learned orderings (was produced in a prior build)
        return 1 if exists $learned_dep_orderings{$dep};

        return 0;
    }

    # Check if a target has any failed dependencies (recursively)
    # Returns the failed dependency name if found, undef otherwise
    sub has_failed_dependency {
        my ($target, $visited) = @_;
        $visited //= {};

        # Avoid infinite recursion
        return undef if $visited->{$target}++;

        # Direct check - is this target itself failed?
        return $target if exists $failed_targets{$target};

        # Get dependencies for this target - use proper key format and check all dep types
        my $key = "$makefile\t$target";
        my @deps;
        my $stem;  # For pattern expansion

        if (exists $fixed_deps{$key}) {
            @deps = @{$fixed_deps{$key}};
        } elsif (exists $pattern_deps{$key}) {
            my $deps_ref = $pattern_deps{$key};
            # Handle both single variant and multiple variants
            @deps = (ref($deps_ref) eq 'ARRAY' && ref($deps_ref->[0]) eq 'ARRAY') ?
                    @{$deps_ref->[0]} :
                    (ref($deps_ref) eq 'ARRAY' ? @$deps_ref : ());
        } elsif (exists $pseudo_deps{$key}) {
            @deps = @{$pseudo_deps{$key}};
        }

        # If no deps found by exact match, try pattern matching (like dispatch_jobs does)
        # - not for a relay's job: its makefile's rules are not ours
        if (!@deps && !$target_to_child{$target}) {
            for my $match (find_matching_patterns($target)) {
                my ($pkey, $match_stem) = @$match;
                {
                        my $deps_ref = $pattern_deps{$pkey} || [];
                        # Handle both single variant and multiple variants
                        @deps = (ref($deps_ref) eq 'ARRAY' && ref($deps_ref->[0]) eq 'ARRAY') ?
                                @{$deps_ref->[0]} :
                                (ref($deps_ref) eq 'ARRAY' ? @$deps_ref : ());
                        # Expand % in dependencies using the stem
                        $stem = $match_stem;
                        @deps = map { my $d = $_; $d =~ s/%/$stem/g; $d } @deps;
                        print STDERR "DEBUG has_failed_dependency: Matched pattern for '$target', expanded deps: [" . join(", ", @deps) . "]\n" if $ENV{SMAK_DEBUG};
                        last;
                }
            }
        }

        # Check each dependency recursively
        for my $dep (@deps) {
            next if $dep =~ /^\.PHONY$/;
            next if $dep !~ /\S/;

            # Expand variables in dependency
            my $expanded_dep = $dep;
            $expanded_dep = expand_dep_text($expanded_dep);

            for my $single_dep (split /\s+/, $expanded_dep) {
                next unless $single_dep =~ /\S/;

                my $failed = has_failed_dependency($single_dep, $visited);
                return $failed if defined $failed;
            }
        }

        return undef;
    }

    # Check if failed target is a dependency of any composite target, and fail them
    # Under -k the composite waits for its other prerequisites first: make
    # decides about a target once all of them are done.
    sub fail_dependent_composite_targets {
        my ($failed_target, $exit_code) = @_;

        for my $comp_target (keys %pending_composite) {
            my $comp = $pending_composite{$comp_target} or next;
            # Check if this failed target is in the composite's dependencies
            next unless grep { $_ eq $failed_target } @{$comp->{deps}};
            print STDERR "Composite target '$comp_target': dependency '$failed_target' failed (exit code $exit_code)\n" if $ENV{SMAK_DEBUG};
            $comp->{failed} //= $exit_code;
            $comp->{deps} = $keep_going ? [grep { $_ ne $failed_target } @{$comp->{deps}}] : [];
            finish_composite($comp_target);
        }
    }

    # A composite target whose prerequisites are all done: made, or (one of
    # them failed) not remade, which fails the composites waiting for it.
    sub finish_composite {
        my ($comp_target) = @_;
        my $comp = $pending_composite{$comp_target} or return;
        return if @{$comp->{deps}};
        delete $pending_composite{$comp_target};
        my $sock = $comp->{master_socket};
        $sock = undef unless $sock && defined fileno($sock);
        if (my $code = $comp->{failed}) {
            $in_progress{$comp_target} = "failed";
            $failed_targets{$comp_target} = $code;
            if ($sock) {
                jm_not_remade($comp_target, $sock);
                print $sock "JOB_COMPLETE $comp_target $code\n";
            }
            check_child_completion($comp_target, $code);
            fail_dependent_composite_targets($comp_target, $code);
        } else {
            vprint "All dependencies complete for composite target '$comp_target'\n";
            $completed_targets{$comp_target} = 1;
            $in_progress{$comp_target} = "done";
            print $sock "JOB_COMPLETE $comp_target 0\n" if $sock;
        }
    }

    # Get next job from the layered queue (O(1) operation)
    # Returns job or undef if no jobs available at current or lower layers
    sub get_next_job_from_layers {
        # Advance layer if current is empty AND no running jobs in current layer
        while ($current_dispatch_layer <= $max_dispatch_layer) {
            my $layer_jobs = $job_layers[$current_dispatch_layer];
            if ($layer_jobs && @$layer_jobs > 0) {
                # Pop job from current layer
                my $job = shift @$layer_jobs;

                # Also remove from flat queue (for compatibility)
                for my $i (0 .. $#job_queue) {
                    if ($job_queue[$i] && $job_queue[$i]{target} eq $job->{target}) {
                        splice(@job_queue, $i, 1);
                        last;
                    }
                }

                print STDERR "DEBUG: Dispatching '$job->{target}' from layer $current_dispatch_layer\n" if $ENV{SMAK_DEBUG};
                return $job;
            }

            # Current layer queue is empty - check if any jobs from this layer are still running
            my $layer_jobs_running = 0;
            for my $task_id (keys %running_jobs) {
                my $rj = $running_jobs{$task_id};
                if (defined $rj->{layer} && $rj->{layer} == $current_dispatch_layer) {
                    $layer_jobs_running++;
                }
            }

            if ($layer_jobs_running > 0) {
                # Jobs from current layer still running - can't advance yet
                print STDERR "DEBUG: Layer $current_dispatch_layer queue empty but $layer_jobs_running jobs still running, waiting\n" if $ENV{SMAK_DEBUG};
                return undef;  # Wait for running jobs to complete
            }

            # Current layer fully complete, advance to next
            $current_dispatch_layer++;
            print STDERR "DEBUG: Advanced to dispatch layer $current_dispatch_layer\n" if $ENV{SMAK_DEBUG};
        }
        return undef;  # No jobs left
    }

    # Dispatch a single job to a specific worker (called when worker reports READY)
    sub dispatch_job_to_worker {
        my ($worker) = @_;

        # Get next job from layered queue
        my $job = get_next_job_from_layers();
        return 0 unless $job;

        my $target = $job->{target};

        # Check if already being dispatched (race prevention)
        if (exists $currently_dispatched{$target}) {
            print STDERR "DEBUG: Target '$target' already dispatched, skipping\n" if $ENV{SMAK_DEBUG};
            return 0;
        }

        # Mark worker as not ready
        $worker_status{$worker}{ready} = 0;

        # Assign task ID
        my $task_id = $next_task_id++;
        $currently_dispatched{$target} = $task_id;
        $in_progress{$target} = $worker;
        $worker_status{$worker}{task_id} = $task_id;

        $running_jobs{$task_id} = {
            target => $target,
            worker => $worker,
            dir => $job->{dir},  # For verify (should be '.')
            exec_dir => $job->{exec_dir} || $job->{dir},  # For worker chdir
            command => $job->{command},
            siblings => $job->{siblings} || [],
            layer => $job->{layer} // 0,
            locs => $job->{locs},  # recipe lines' places (error messages)
            env => $job->{env},    # kept for a retry
            pre_mtime => file_mtime($target),   # .DELETE_ON_ERROR
        };

        # Send task to worker with split commands for efficient execution
        send_task_env($worker, $job);
        print $worker "TASK $task_id\n";
        # Use exec_dir for worker chdir (falls back to dir for backwards compatibility)
        my $worker_dir = $job->{exec_dir} || $job->{dir};
        # Make dir relative to project root so sshfs-based remote workers can resolve it
        # Only for new multi-host mode; legacy SSH uses absolute paths
        if (@ssh_hosts && $worker_dir =~ m{^/} && $project_root) {
            my $rel = $worker_dir;
            if ($rel =~ s{^\Q$project_root\E/?}{}) {
                $worker_dir = $rel || '.';
            }
        }
        print $worker "DIR $worker_dir\n";

        # Send external commands (each executed directly without shell)
        # If external_commands not set, generate from command
        my @ext_cmds;
        my @builtins;
        if ($job->{external_commands}) {
            @ext_cmds = @{$job->{external_commands}};
            @builtins = $job->{trailing_builtins} ? @{$job->{trailing_builtins}} : ();
        } elsif ($job->{command} && $job->{command} =~ /\S/) {
            # Generate external_commands from command (for jobs created during expansion)
            my ($ext_ref, $builtin_ref) = split_command_parts($job->{command});
            @ext_cmds = @$ext_ref;
            @builtins = @$builtin_ref;
        }

        # Assert no unexpanded variables before sending to worker
        for my $cmd (@ext_cmds, @builtins) {
            assert_no_unexpanded_vars($cmd, $target, 'dispatch');
        }

        my $cmds_tag = $dry_run_mode ? "EXTERNAL_CMDS_DRY" : "EXTERNAL_CMDS";
        print $worker "$cmds_tag " . scalar(@ext_cmds) . "\n";
        for my $cmd (@ext_cmds) {
            if ($ENV{SMAK_DEBUG}) {
                my $debug_cmd = $cmd;
                $debug_cmd =~ s/\n/\\n/g;
                print STDERR "DEBUG DISPATCH: Sending cmd to worker: [$debug_cmd]\n";
            }
            print $worker "$cmd\n";
        }

        print $worker "TRAILING_BUILTINS " . scalar(@builtins) . "\n";
        for my $cmd (@builtins) {
            print $worker "$cmd\n";
        }

        $worker->flush();

        vprint "Dispatched task $task_id: $target (layer " . ($job->{layer} // 0) . ")\n";

        echo_job_command($job);

        broadcast_observers("DISPATCHED $task_id $target");
        return 1;
    }

    # New layer-based dispatch (temporarily disabled for debugging)
    sub dispatch_jobs_layered {
	my ($do,$block) = @_;
	my $j = 0;

        check_queue_state("dispatch_jobs start");

        # Layer-based dispatch: jobs in layer N depend only on layers < N
        # When dispatching from layer N, all layers < N are already complete
        while (@job_queue > 0 || $current_dispatch_layer <= $max_dispatch_layer) {
            # Find a ready worker
            my $ready_worker;
            for my $worker (@workers) {
                if ($worker_status{$worker}{ready}) {
                    $ready_worker = $worker;
                    last;
                }
            }
            if (!$ready_worker) {
                print STDERR "DEBUG: No ready workers\n" if $ENV{SMAK_DEBUG};
                last;
            }

            # Dispatch next job from current layer to this worker
            if (dispatch_job_to_worker($ready_worker)) {
                $j++;
                if ($block) {
                    wait_for_worker_done($ready_worker);
                }
                if (defined $do && $do == 1) {
                    last;  # Only dispatch one job
                }
            } else {
                # No more jobs available
                last;
            }
        }

        check_queue_state("dispatch_jobs end") if @job_queue;
        return $j;
    }

    # Original dispatch_jobs code (restored for testing)
    sub dispatch_jobs {
	my ($do,$block) = @_;
	my $j = 0;

        # Don't dispatch if stop was requested due to failure
        return 0 if $stop_requested;

        check_queue_state("dispatch_jobs start");

        # Debug: Show entry state
        if ($ENV{SMAK_DEBUG}) {
            my $ready_count = 0;
            for my $w (@workers) {
                $ready_count++ if $worker_status{$w}{ready};
            }
            print STDERR "DEBUG dispatch_jobs: Entering with " . scalar(@job_queue) . " jobs queued, " .
                         "$ready_count/" . scalar(@workers) . " workers ready, " .
                         "current_layer=$current_dispatch_layer, max_layer=$max_dispatch_layer\n";
        }

        while (@job_queue) {
            # Find a ready worker
            my $ready_worker;
            for my $worker (@workers) {
                if ($worker_status{$worker}{ready}) {
                    $ready_worker = $worker;
                    last;
                }
            }
            if (! $ready_worker) {
   	        warn "No workers ready, exiting dispatch loop\n" if $ENV{SMAK_DEBUG};
		last; # No workers available
	    }

            # CRITICAL: Mark worker as not ready IMMEDIATELY to prevent race conditions
            # If we don't find a suitable job, we'll mark it ready again below
            $worker_status{$ready_worker}{ready} = 0;

            # Find next job whose dependencies are all satisfied
            my $job_index = -1;
            my $skipped_for_order_only = 0;  # Track jobs skipped due to order-only deps
            my $skipped_for_layer = 0;       # Track jobs skipped due to layer
            # When builtin forks are running, multiple child relays contribute
            # jobs at different layer depths to the same queue.  Disable the
            # layer gate so the dep check alone controls dispatch ordering —
            # this prevents cross-relay deadlocks (Gotcha #28).
            # The same holds for sub-makes run by workers (zstd's
            # `+$(MAKE) $@ BUILD_DIR=..`) and relays already connected.
            my $bypass_layers = keys(%builtin_fork_pipes) > 0 || @child_sockets > 0
                || grep { runs_sub_make($running_jobs{$_}{command}) } keys %running_jobs;
            for my $i (0 .. $#job_queue) {
                my $job;
                my $target;

		# Skip/remove any undefined entries at this position
		while ($i <= $#job_queue) {
		    $job = $job_queue[$i];
		    if (! defined $job) {
			warn "ERROR: bad job-queue entry at $i, removed\n";
			splice (@job_queue,$i,1);
			# Check same position again (new job moved into this slot)
			next;
		    }
		    $target = $job->{target};
		    if (! defined $target) {
			warn "ERROR: no target for job-queue entry at $i, removed\n";
			splice (@job_queue,$i,1);
			# Check same position again
			next;
		    }
		    # Found valid job, exit the while loop
		    last;
		}

	        # If we've gone past the end of the queue, exit the for loop
	        last if ($i > $#job_queue);

                # LAYER CHECK: Skip jobs in layers higher than current dispatch layer
                # Jobs in higher layers depend on jobs in lower layers - can't run until
                # all lower layer jobs are complete (skip silently to avoid log spam)
                # Exception: when $bypass_layers is set (second pass), skip layer gate
                # to handle cross-relay deadlocks where child relays submit jobs at
                # different layer depths into the same queue.
                # A relay's jobs wait until it has sent them all (see the
                # CHILD_DONE post-processing)
                next if $job->{from_child} && !$job->{child_ready};

                my $job_layer = $job->{layer} // 0;
                if ($job_layer > $current_dispatch_layer && !$bypass_layers) {
                    print STDERR "DEBUG dispatch: Skipping job '$target' (layer $job_layer > current $current_dispatch_layer)\n" if $ENV{SMAK_DEBUG} && $skipped_for_layer < 3;
                    $skipped_for_layer++;
                    next;
                }

                print STDERR "\n=== DEBUG dispatch: Checking job [$i] '$target' (layer $job_layer) ===\n" if $ENV{SMAK_DEBUG};

                # Check if this job's dependencies are satisfied
                my $key = "$makefile\t$target";
                my @deps;
                my $stem;  # For pattern expansion
                my $has_explicit_rule = 0;  # Track if target has explicit rule (don't apply pattern rules)

                # FIRST: Check if the job has stored deps (set during queueing, required for compound targets)
                if ($job->{deps} && @{$job->{deps}}) {
                    @deps = @{$job->{deps}};
                    print STDERR "DEBUG dispatch: Using stored deps for '$target': [" . join(", ", @deps) . "]\n" if $ENV{SMAK_DEBUG};
                } elsif ($job->{from_child}) {
                    # A relay sends its own makefile's prerequisites (none
                    # here); this makefile's rules (`%.o: %.c`) don't apply.
                    $has_explicit_rule = 1;
                } elsif (exists $fixed_deps{$key}) {
                    @deps = @{$fixed_deps{$key} || []};
                    # Check if there's an explicit rule for this target
                    $has_explicit_rule = exists $fixed_rule{$key} && $fixed_rule{$key} =~ /\S/;
                } elsif (exists $pattern_deps{$key}) {
                    my $deps_ref = $pattern_deps{$key} || [];
                    # Handle both single variant and multiple variants
                    @deps = (ref($deps_ref) eq 'ARRAY' && ref($deps_ref->[0]) eq 'ARRAY') ?
                            @{$deps_ref->[0]} :
                            (ref($deps_ref) eq 'ARRAY' ? @$deps_ref : ());
                } elsif (exists $pseudo_deps{$key}) {
                    @deps = @{$pseudo_deps{$key} || []};
                }

                # If no deps found by exact match and no explicit rule, try suffix rules first, then pattern matching
                # Targets with explicit rules should NOT have pattern rule deps added
                if (!@deps && !$has_explicit_rule) {
                    # Try suffix rules FIRST (they take precedence over built-in pattern rules)
                    my $job_dir = $job->{dir} || '.';
                    if ($target =~ /^(.+)(\.[^.\/]+)$/) {
                        my ($base, $target_suffix) = ($1, $2);
                        for my $source_suffix (@suffixes) {
                            my $suffix_key = "$makefile\t$source_suffix\t$target_suffix";
                            if (exists $suffix_rule{$suffix_key}) {
                                my $source = "$base$source_suffix";
                                my $resolved_source = resolve_vpath($source, $job_dir);
                                if (-f $resolved_source || -f "$job_dir/$source") {
                                    $stem = $base;
                                    push @deps, $source unless grep { $_ eq $source } @deps;
                                    print STDERR "DEBUG dispatch: Using suffix rule $source_suffix$target_suffix for $target, deps: [$source]\n" if $ENV{SMAK_DEBUG};
                                    last;
                                }
                            }
                        }
                    }
                }

                # Fall back to pattern rules if no deps found (explicit recipes never get implicit deps)
                if (!@deps && !$has_explicit_rule && !$job->{from_child}) {
                    my $job_dir = $job->{dir} || '.';
                    DISPATCH_PATTERN: for my $match (find_matching_patterns($target)) {
                        my ($pkey, $match_stem) = @$match;
                        my $pattern = (split /\t/, $pkey, 2)[1];
                        {
                                my $deps_ref = $pattern_deps{$pkey} || [];
                                $stem = $match_stem;

                                # Check if we have multiple variants (array of arrays)
                                if (ref($deps_ref) eq 'ARRAY' && @$deps_ref && ref($deps_ref->[0]) eq 'ARRAY') {
                                    # Multiple variants - find one whose source file exists
                                    my $found_variant = 0;
                                    for my $vi (0 .. $#$deps_ref) {
                                        my @variant_deps = @{$deps_ref->[$vi]};
                                        @variant_deps = map { my $d = $_; $d =~ s/%/$stem/g; $d } @variant_deps;
                                        # Check if the first dep (source file) exists
                                        my $source = $variant_deps[0];
                                        my $resolved_source = defined $source ? resolve_vpath($source, $job_dir) : undef;
                                        if (!defined $source || -f $resolved_source || -f "$job_dir/$source") {
                                            @deps = @variant_deps;
                                            print STDERR "DEBUG dispatch: Matched pattern '$pattern' variant $vi for '$target' (stem='$stem', source exists)\n" if $ENV{SMAK_DEBUG};
                                            $found_variant = 1;
                                            last DISPATCH_PATTERN;
                                        }
                                    }
                                    # If no variant's source exists, use the first variant
                                    if (!$found_variant) {
                                        @deps = @{$deps_ref->[0]};
                                        @deps = map { my $d = $_; $d =~ s/%/$stem/g; $d } @deps;
                                        print STDERR "DEBUG dispatch: Matched pattern '$pattern' for '$target' (stem='$stem', using default variant)\n" if $ENV{SMAK_DEBUG};
                                        last DISPATCH_PATTERN;
                                    }
                                } else {
                                    # Single variant or flat deps array
                                    @deps = ref($deps_ref) eq 'ARRAY' ? @$deps_ref : ();
                                    @deps = map { my $d = $_; $d =~ s/%/$stem/g; $d } @deps;
                                    print STDERR "DEBUG dispatch: Matched pattern '$pattern' for '$target', stem='$stem', expanded deps: [" . join(", ", @deps) . "]\n" if $ENV{SMAK_DEBUG};
                                    # NOTE: Don't resolve vpath here - dependency names must stay as-is
                                    # for hash lookups (completed_targets, failed_targets, in_progress).
                                    # Vpath resolution happens when checking if files exist.
                                    last DISPATCH_PATTERN;
                                }
                            }
                    }
                }

                # Also check order-only prerequisites (specified after | in makefile rules)
                # These must be built before the target can run, but don't affect rebuild decisions
                my @order_only_deps;
                # FIRST: Check if the job has stored order_only_deps (for compound targets)
                if ($job->{order_only_deps} && @{$job->{order_only_deps}}) {
                    @order_only_deps = @{$job->{order_only_deps}};
                    print STDERR "DEBUG dispatch: Using stored order-only deps for '$target': [" . join(", ", @order_only_deps) . "]\n" if $ENV{SMAK_DEBUG};
                } else {
                    # No stored deps, look them up by key
                    if (exists $fixed_order_only{$key}) {
                        push @order_only_deps, @{$fixed_order_only{$key}};
                        print STDERR "DEBUG dispatch: Found order-only for key '$key': " . join(", ", @order_only_deps) . "\n" if $ENV{SMAK_DEBUG};
                    } elsif ($target =~ /STD\.STANDARD/) {
                        # Debug: show all keys that might match for STD.STANDARD
                        print STDERR "DEBUG dispatch: No order-only for key '$key', checking available keys...\n" if $ENV{SMAK_DEBUG};
                        for my $k (keys %fixed_order_only) {
                            print STDERR "DEBUG dispatch:   available key: '$k' => " . join(", ", @{$fixed_order_only{$k}}) . "\n" if $ENV{SMAK_DEBUG};
                        }
                    }
                    if (exists $pattern_order_only{$key}) {
                        my $oo_ref = $pattern_order_only{$key};
                        if (ref($oo_ref) eq 'ARRAY') {
                            if (@$oo_ref && ref($oo_ref->[0]) eq 'ARRAY') {
                                push @order_only_deps, @{$oo_ref->[0]};
                            } else {
                                push @order_only_deps, @$oo_ref;
                            }
                        }
                    }
                    if (exists $pseudo_order_only{$key}) {
                        push @order_only_deps, @{$pseudo_order_only{$key}};
                    }
                }
                # Expand % in order-only deps if we have a stem
                if ($stem && @order_only_deps) {
                    @order_only_deps = map { my $d = $_; $d =~ s/%/$stem/g; $d } @order_only_deps;
                }
                @order_only_deps = grep { $_ ne '' } @order_only_deps;

                # Expand variables in order-only deps and split on whitespace
                my @expanded_order_only;
                for my $dep (@order_only_deps) {
                    $dep = expand_dep_text($dep);
                    # Split on whitespace in case variable expanded to multiple targets
                    push @expanded_order_only, split /\s+/, $dep;
                }
                @order_only_deps = grep { $_ ne '' } @expanded_order_only;

                # Add order-only deps to a separate list for checking (not to @deps which affects $<)
                # We'll check both @deps and @order_only_deps for completion

                print STDERR "DEBUG dispatch: Checking job '$target', deps: [" . join(", ", @deps) . "]" .
                             (@order_only_deps ? ", order-only: [" . join(", ", @order_only_deps) . "]" : "") . "\n" if $ENV{SMAK_DEBUG};

                # IMPORTANT: Check order-only deps FIRST before checking regular deps
                # Order-only deps must exist/be complete before we even consider this job
                # This prevents us from checking regular deps (which may be queued) when the
                # order-only prerequisite (like bin/nvc) hasn't been built yet
                my $order_only_satisfied = 1;
                my $order_only_failed = 0;
                for my $dep (@order_only_deps) {
                    next if $dep =~ /^\.PHONY$/;
                    next if $dep !~ /\S/;
                    for my $single_dep (split /\s+/, $dep) {
                        next unless $single_dep =~ /\S/;

                        # First check if order-only dep has failed
                        if (exists $failed_targets{$single_dep}) {
                            print STDERR "Job '$target' FAILED: order-only dependency '$single_dep' failed (exit $failed_targets{$single_dep})\n";
                            $in_progress{$target} = "failed";
                            $failed_targets{$target} = $failed_targets{$single_dep};
                            splice(@job_queue, $i, 1);
                            fail_dependent_composite_targets($target, $failed_targets{$single_dep});
                            check_child_completion($target, $failed_targets{$single_dep});
                            $order_only_failed = 1;
                            last;
                        }

                        my $dep_path = $single_dep =~ m{^/} ? $single_dep : "$job->{exec_dir}/$single_dep";

                        # FIRST check if dep is currently being built - if so, must wait
                        # This takes precedence over stale $completed_targets from previous sessions
                        print STDERR "DEBUG dispatch:   Checking order-only dep '$single_dep' for job '$target'\n" if $ENV{SMAK_DEBUG};
                        print STDERR "DEBUG dispatch:     dep_path='$dep_path', exists_in_progress=" . (exists $in_progress{$single_dep} ? "yes($in_progress{$single_dep})" : "no") . "\n" if $ENV{SMAK_DEBUG};
                        if (exists $in_progress{$single_dep}) {
                            my $status = $in_progress{$single_dep};
                            if ($status && $status ne 'done' && $status ne 'failed') {
                                print STDERR "DEBUG dispatch:   Order-only dep '$single_dep' is in progress (status='$status'), waiting\n" if $ENV{SMAK_DEBUG};
                                $order_only_satisfied = 0;
                                last;
                            }
                        }

                        # Order-only dep is satisfied ONLY if the file actually exists
                        # For order-only deps, we need the FILE to exist, not just tracking state
                        # (This prevents stale $completed_targets from allowing premature dispatch)
                        # Exception: phony targets don't have files
                        my $is_phony_dep = is_phony_target($single_dep);
                        my $file_exists = -e $dep_path;
                        # A target made this session is done whether or not it made a file
                        # (GNU make: a target with prerequisites and no recipe, or a recipe
                        # that writes no file, is done once it has run).
                        # in_progress and phony_ran_this_session are this build's.
                        my $ran_now = exists $phony_ran_this_session{$single_dep} ||
                                       (($in_progress{$single_dep} // '') eq 'done');
                        my $is_complete = $ran_now || ($is_phony_dep ?
                                         exists $completed_targets{$single_dep} :
                                         $file_exists);

                        print STDERR "DEBUG dispatch:     is_phony=$is_phony_dep, file_exists=$file_exists, is_complete=$is_complete\n" if $ENV{SMAK_DEBUG};

                        unless ($is_complete) {
                            print STDERR "DEBUG dispatch:   Order-only dep '$single_dep' not satisfied (file_exists=$file_exists), skipping job '$target'\n" if $ENV{SMAK_DEBUG};
                            $order_only_satisfied = 0;
                            last;
                        }
                    }
                    last if $order_only_failed;
                    last unless $order_only_satisfied;
                }
                next if $order_only_failed;
                unless ($order_only_satisfied) {
                    # Order-only deps not ready - skip this job entirely for now
                    $skipped_for_order_only++;
                    next;
                }

                # Now check regular deps (order-only deps already verified above)
                my @all_deps_to_check = @deps;

                # Check if any dependency has failed - if so, fail this job too
                my $has_failed_dep = 0;
                for my $dep (@all_deps_to_check) {
                    next if $dep =~ /^\.PHONY$/;
                    next if $dep !~ /\S/;
                    for my $single_dep (split /\s+/, $dep) {
                        next unless $single_dep =~ /\S/;
                        if (exists $failed_targets{$single_dep}) {
                            print STDERR "Job '$target' FAILED: dependency '$single_dep' failed (exit $failed_targets{$single_dep})\n" if $ENV{SMAK_DEBUG};
                            jm_not_remade($target);
                            $in_progress{$target} = "failed";
                            $failed_targets{$target} = $failed_targets{$single_dep};
                            splice(@job_queue, $i, 1);  # Remove from queue
                            # Check if this failed target is a dependency of any composite target
                            fail_dependent_composite_targets($target, $failed_targets{$single_dep});
                            check_child_completion($target, $failed_targets{$single_dep});
                            $has_failed_dep = 1;
                            last;
                        }
                    }
                    last if $has_failed_dep;
                }
                next if $has_failed_dep;

                # Check if all dependencies are completed
                my $deps_satisfied = 1;
                my $has_unbuildable_dep = 0;
                for my $dep (@all_deps_to_check) {
                    next if $dep =~ /^\.PHONY$/;
                    next if $dep !~ /\S/;

                    # Expand variables in dependency
                    my $expanded_dep = $dep;
                    while ($expanded_dep =~ /\$MV\{([^}]+)\}/) {
                        my $var = $1;
                        my $val = $MV{$var} // '';
                        $expanded_dep =~ s/\$MV\{\Q$var\E\}/$val/;
                    }

                    # Split on whitespace in case multiple dependencies are in one string
                    for my $single_dep (split /\s+/, $expanded_dep) {
                        next unless $single_dep =~ /\S/;

                        # Check if dependency is completed or exists as file
                        # For expanded subdirectory jobs, deps may already be root-relative (e.g., "ivlpp/lexor.lex")
                        # Don't double-prefix if dependency already starts with job dir
                        my $dep_path;
                        if ($single_dep =~ m{^/}) {
                            $dep_path = $single_dep;  # Absolute path
                        } elsif ($single_dep =~ m{^\Q$job->{dir}\E/}) {
                            $dep_path = $single_dep;  # Already root-relative with job dir prefix
                        } elsif (-e $single_dep) {
                            $dep_path = $single_dep;  # File exists as-is from root
                        } else {
                            $dep_path = "$job->{dir}/$single_dep";  # Relative to job dir
                        }

                        # If file doesn't exist, try vpath resolution
                        if (!-e $dep_path) {
                            my $resolved = resolve_vpath($single_dep, $job->{dir});
                            if ($resolved ne $single_dep) {
                                $dep_path = $resolved =~ m{^/} ? $resolved : "$job->{dir}/$resolved";
                                print STDERR "DEBUG dispatch:     vpath resolved '$single_dep' to '$resolved'\n" if $ENV{SMAK_DEBUG};
                            }
                        }

                        # Only print debug for non-trivial cases (skip satisfied dependencies to reduce noise)
                        # Also check phony_ran_this_session for phony targets that completed but weren't cached
                        my $is_satisfied = (exists $completed_targets{$single_dep} || exists $phony_ran_this_session{$single_dep}) &&
                                          (!exists $in_progress{$single_dep} ||
                                           $in_progress{$single_dep} eq 'done' ||
                                           !$in_progress{$single_dep});

                        if (!$is_satisfied && $ENV{SMAK_DEBUG}) {
                            print STDERR "DEBUG dispatch:   Checking dep '$single_dep' for target '$target'\n";
                            print STDERR "DEBUG dispatch:     completed_targets: " . (exists $completed_targets{$single_dep} ? "YES" : "NO") . "\n";
                            print STDERR "DEBUG dispatch:     in_progress: " . (exists $in_progress{$single_dep} ? $in_progress{$single_dep} : "NO") . "\n";
                        }

                        # If the dependency was recently completed, verify it actually exists on disk
                        # to avoid race conditions where the file isn't visible yet due to filesystem buffering
                        if ($completed_targets{$single_dep} || $phony_ran_this_session{$single_dep}) {
                            # With auto-rescan, FUSE monitoring, or dry-run mode, we can trust completed_targets
                            # because deleted files are automatically detected (or files won't exist in dry-run)
                            if ($auto_rescan || $fuse_auto_clear || $dry_run_mode) {
                                # File monitoring active or dry-run mode - trust completed_targets
                                # (Files would have been removed if deleted, or won't exist in dry-run)
                            } elsif (-e $dep_path) {
                                # No monitoring - verify file exists on disk
                            } elsif (exists $pending_composite{$single_dep}) {
                                # Composite target (phony/aggregator), no file needed
                            } elsif (exists $pseudo_deps{"$makefile\t$single_dep"}) {
                                # Phony target defined in Makefile, no file needed
                            } elsif ($single_dep =~ /^(all|clean|install|test|check|depend|dist|
                                                       distclean|maintainer-clean|mostlyclean|
                                                       cmake_check_build_system|cmake_force|help|list|
                                                       package|preinstall|rebuild_cache|edit_cache)$/x) {
                                # Common phony target, no file needed
                            } else {
                                # Target marked complete but file not visible - verify with retries
                                unless (verify_target_exists($single_dep, $job->{dir})) {
                                    $deps_satisfied = 0;
                                    vprint "Job '$target' waiting for dependency '$single_dep' (completed but not yet visible)\n" if $ENV{SMAK_DEBUG};
                                    last;
                                }
                            }
                        } elsif (-e $dep_path) {
                            # File exists on disk - but check if it's being rebuilt
                            if ($in_progress{$single_dep} &&
                                $in_progress{$single_dep} ne "done" &&
                                $in_progress{$single_dep} ne "failed") {
                                # Dependency is being rebuilt - wait for it
                                $deps_satisfied = 0;
                                print STDERR "  Job '$target' waiting for dependency '$single_dep' (being rebuilt)\n" if $ENV{SMAK_DEBUG};
                                last;
                            }
                            # Pre-existing source file or already built, OK to proceed
                        } elsif (exists $in_progress{$single_dep} &&
                                 $in_progress{$single_dep} ne "done" &&
                                 $in_progress{$single_dep} ne "failed") {
                            # Check if dependency is actually being built (has a worker) vs just queued
                            my $dep_status = $in_progress{$single_dep};
                            # Worker references stringify to "GLOB(0x...)" or are objects
                            # Status strings are: "queued", "pending", "sibling:..."
                            my $is_building = ref($dep_status) || $dep_status =~ /^GLOB\(/;

                            if ($is_building) {
                                # Dependency is currently building on a worker - wait for it
                                $deps_satisfied = 0;
                                print STDERR "  Job '$target' waiting for dependency '$single_dep' (building)\n" if $ENV{SMAK_DEBUG};
                                print STDERR "DEBUG dispatch:     Set deps_satisfied=0 for '$target' due to '$single_dep' in_progress (building)\n" if $ENV{SMAK_DEBUG};
                                last;
                            } elsif ($dep_status =~ /^(queued|pending)$/) {
                                # Dependency is queued but not yet dispatched - must wait
                                $deps_satisfied = 0;
                                print STDERR "DEBUG dispatch:     Dep '$single_dep' is queued/pending, must wait\n" if $ENV{SMAK_DEBUG};
                                last;
                            } elsif ($dep_status =~ /^sibling:/) {
                                # Dependency is part of a composite target being built
                                $deps_satisfied = 0;
                                print STDERR "  Job '$target' waiting for dependency '$single_dep' (sibling in progress)\n" if $ENV{SMAK_DEBUG};
                                last;
                            } elsif ($dep_status eq 'builtin_fork') {
                                # Dependency dispatched as builtin fork (recursive make) - wait for it
                                $deps_satisfied = 0;
                                print STDERR "  Job '$target' waiting for dependency '$single_dep' (builtin fork in progress)\n" if $ENV{SMAK_DEBUG};
                                last;
                            } else {
                                # Unknown status - be conservative and wait
                                $deps_satisfied = 0;
                                print STDERR "  Job '$target' waiting for dependency '$single_dep' (status: $dep_status)\n" if $ENV{SMAK_DEBUG};
                                last;
                            }
                        } else {
                            # Dependency not completed and doesn't exist
                            print STDERR "DEBUG dispatch:     Dep '$single_dep' not completed and doesn't exist\n" if $ENV{SMAK_DEBUG};
                            # Check if the dependency has failed dependencies (transitively)
                            my $failed_dep = has_failed_dependency($single_dep);
                            print STDERR "DEBUG dispatch:     has_failed_dependency returned: " . (defined $failed_dep ? "'$failed_dep'" : "undef") . "\n" if $ENV{SMAK_DEBUG};
                            if (defined $failed_dep) {
                                # Dependency cannot be built - fail this job too
                                print STDERR "Job '$target' FAILED: dependency '$single_dep' cannot be built (depends on failed target '$failed_dep')\n" if $ENV{SMAK_DEBUG};
                                jm_not_remade($target);
                                $in_progress{$target} = "failed";
                                $failed_targets{$target} = $failed_targets{$failed_dep};
                                splice(@job_queue, $i, 1);  # Remove from queue
                                # Check if this failed target is a dependency of any composite target
                                fail_dependent_composite_targets($target, $failed_targets{$failed_dep});
                                check_child_completion($target, $failed_targets{$failed_dep});
                                $has_unbuildable_dep = 1;
                                last;
                            } else {
                                # Check if this dependency can actually be built
                                if (!can_build_target($single_dep, $job->{dir})) {
                                    # Can't build it now — but might another job produce it?
                                    if (might_be_produced($single_dep)) {
                                        # Defer: skip this job, try again when more work completes
                                        $deferred_deps{$target} = { dep => $single_dep, since => $deferred_progress };
                                        $deps_satisfied = 0;
                                        print STDERR "Deferring '$target': dep '$single_dep' might be produced later\n" if $ENV{SMAK_DEBUG};
                                        last;
                                    }
                                    # Truly unbuildable — no rule, no source file, no hope
                                    print STDERR "Job '$target' FAILED: dependency '$single_dep' cannot be built (no rule or source file found)\n";
                                    $in_progress{$target} = "failed";
                                    $failed_targets{$target} = 1;  # Generic failure code
                                    splice(@job_queue, $i, 1);  # Remove from queue
                                    fail_dependent_composite_targets($target, 1);
                                    check_child_completion($target, 1);
                                    $has_unbuildable_dep = 1;
                                    last;
                                }
                                # Dependency is still building or queued
                                $deps_satisfied = 0;
                                print STDERR "  Job '$target' waiting for dependency '$single_dep'\n" if $ENV{SMAK_DEBUG};
                                print STDERR "DEBUG dispatch:     Set deps_satisfied=0 for '$target' due to '$single_dep'\n" if $ENV{SMAK_DEBUG};
                                last;
                            }
                        }
                    }

                    last if $has_unbuildable_dep;
                    last unless $deps_satisfied;
                }
                next if $has_unbuildable_dep;

                if ($deps_satisfied) {
                    print STDERR "DEBUG dispatch: Job '$target' has all dependencies satisfied, will dispatch\n" if $ENV{SMAK_DEBUG};

                    # Clear deferred state if this job was previously deferred
                    if (exists $deferred_deps{$target}) {
                        my $dep = $deferred_deps{$target}{dep};
                        # Learn the ordering: this dep was produced by some other job
                        $learned_dep_orderings{$dep} //= $target;
                        print STDERR "Undeferred '$target': dep '$dep' now available\n" if $ENV{SMAK_DEBUG};
                        delete $deferred_deps{$target};
                    }

                    $job_index = $i;
                    last;  # Dispatch first satisfiable job immediately
                } else {
                    print STDERR "DEBUG dispatch: Job '$target' dependencies NOT satisfied, skipping\n" if $ENV{SMAK_DEBUG};
                }
            }

            # No job with satisfied dependencies found
            if ($job_index < 0) {
                # Restore worker to ready state since we didn't use it
                $worker_status{$ready_worker}{ready} = 1;

                # Try to advance to next layer if current layer is complete
                # Current layer is complete when: no queued jobs in this layer AND no running jobs in this layer
                my $current_layer_queued = 0;
                my $current_layer_running = 0;

                for my $qjob (@job_queue) {
                    my $jl = $qjob->{layer} // 0;
                    if ($jl == $current_dispatch_layer) {
                        $current_layer_queued++;
                    }
                }

                for my $task_id (keys %running_jobs) {
                    my $rj = $running_jobs{$task_id};
                    # A job running a sub-make (e.g. automake's recursive
                    # `$(MAKE) all-am` wrapped in shell) finishes only after
                    # the jobs its child smak submits: waiting for it deadlocks.
                    next if runs_sub_make($rj->{command});
                    if (defined $rj->{layer} && $rj->{layer} == $current_dispatch_layer) {
                        $current_layer_running++;
                    }
                }

                my $layer_advanced = 0;
                if ($current_layer_queued == 0 && $current_layer_running == 0) {
                    # Current layer fully complete - find next layer with jobs
                    for my $next_layer ($current_dispatch_layer + 1 .. $#job_layers) {
                        if ($job_layers[$next_layer] && @{$job_layers[$next_layer]} > 0) {
                            $current_dispatch_layer = $next_layer;
                            print STDERR "DEBUG: Layer complete, advancing to dispatch layer $current_dispatch_layer\n" if $ENV{SMAK_DEBUG};
                            $layer_advanced = 1;
                            last;  # Found new layer, break out of layer-search loop
                        }
                    }
                }

                # If we advanced to a new layer, retry dispatching from that layer
                if ($layer_advanced) {
                    next;  # Retry the outer while loop with the new layer
                }

                if ($current_layer_running > 0) {
                    # Jobs still running in current layer - wait for them
                    print STDERR "DEBUG: Layer $current_dispatch_layer has $current_layer_running running jobs, waiting\n" if $ENV{SMAK_DEBUG};
                    last;  # Exit dispatch loop, will retry when jobs complete
                }

                # Determine why we couldn't dispatch - waiting for layer vs truly stuck
                if ($skipped_for_order_only > 0 || $skipped_for_layer > 0 || keys %deferred_deps) {
                    # Not stuck - waiting for layers, order-only deps, or deferred deps to resolve
                    print STDERR "DEBUG: Waiting for layer $current_dispatch_layer to drain " .
                                 "($skipped_for_layer higher-layer, $skipped_for_order_only order-only, " .
                                 scalar(keys %deferred_deps) . " deferred)\n" if $ENV{SMAK_DEBUG};
                } elsif ($ENV{SMAK_DEBUG}) {
                    print STDERR "No jobs with satisfied dependencies (stuck!)\n";
                    print STDERR "Current layer: $current_dispatch_layer, max layer: $max_dispatch_layer\n";
                    print STDERR "Job queue has " . scalar(@job_queue) . " jobs:\n";
                    my $max_show = @job_queue < 10 ? $#job_queue : 9;
                    for my $i (0 .. $max_show) {
                        my $job = $job_queue[$i];
                        my $jl = $job->{layer} // 0;
                        print STDERR "  [$i] $job->{target} (layer $jl)\n";
                    }
                    print STDERR "  ...\n" if @job_queue > 10;
                }
                last;
            }

            # Double-check that the job isn't already being dispatched
            # (race condition prevention)
            my $job = $job_queue[$job_index];
            if (exists $in_progress{$job->{target}}) {
                my $status = $in_progress{$job->{target}};
                # Skip if actually building (has a worker reference or GLOB)
                # Don't skip if status is "queued", "pending", "done", or "failed"
                my $is_building = ref($status) || $status =~ /^GLOB\(/;
                if ($is_building) {
                    # Job is already being built - skip it
                    print STDERR "RACE CONDITION PREVENTED: Job '$job->{target}' already in progress (status: $status), skipping duplicate dispatch\n" if $ENV{SMAK_DEBUG};
                    splice(@job_queue, $job_index, 1);  # Remove duplicate from queue
                    next;  # Try next job
                }
            }

            # Dispatch the job
            # CRITICAL: Get target BEFORE removing from queue to minimize race window
            my $peek_job = $job_queue[$job_index];
            my $target = $peek_job->{target};

            # Skip jobs for targets already completed (e.g., placeholder jobs for compound target siblings)
            # When a compound target completes, it marks its siblings as done, so their placeholders
            # should be removed from the queue rather than dispatched.
            if (exists $completed_targets{$target}) {
                print STDERR "DEBUG: Skipping already-completed target '$target' (placeholder removed)\n" if $ENV{SMAK_DEBUG};
                splice(@job_queue, $job_index, 1);
                check_child_completion($target, 0);   # its relay waits for it
                next;
            }

            # ASSERTION: Check for duplicate dispatch BEFORE incrementing task_id
            if (exists $currently_dispatched{$target}) {
                my $existing_task = $currently_dispatched{$target};
                print STDERR "DEBUG: DUPLICATE DISPATCH DETECTED! Target '$target' already dispatched as task $existing_task\n";
                assert_or_die(0, "Attempting to dispatch '$target' but it's already dispatched as task $existing_task");
            }

            # Try to execute command as a built-in (avoids worker round-trip)
            # This handles compound commands like "(rm -f *.o || true) && (rm -f src/*.o || true)"
            my $peek_cmd = $peek_job->{command};
            if (defined $peek_cmd && $peek_cmd =~ /\S/) {
                # Change to job directory for built-in execution
                my $saved_dir;
                if ($peek_job->{dir} && $peek_job->{dir} ne '.') {
                    use Cwd 'getcwd';
                    $saved_dir = getcwd();
                    if (!chdir($peek_job->{dir})) {
                        warn "Cannot chdir to $peek_job->{dir}: $!\n" if $ENV{SMAK_DEBUG};
                        $saved_dir = undef;  # Don't try to restore
                    }
                }

                my $builtin_exit;
                if ($peek_job->{recheck_after_deps} && job_up_to_date($peek_job)) {
                    # Queued because a prerequisite was to be remade, which
                    # left it no newer than the target: nothing to do, as in make
                    # (lz4: liblz4.so -> liblz4.so.1, relinked by every -j run)
                    print STDERR "DEBUG: '$target' up to date after its prerequisites\n" if $ENV{SMAK_DEBUG};
                    $builtin_exit = 0;
                } else {
                    {
                        local $builtin_before_hook = sub { echo_job_command($peek_job) };
                        $builtin_exit = $no_builtins ? undef : try_execute_compound_builtin($peek_cmd);
                    }
                    echo_job_command($peek_job) if defined $builtin_exit;
                }

                # Restore directory
                chdir($saved_dir) if defined $saved_dir;

                if (defined $builtin_exit) {
                    # Command was handled as built-in - no need for worker
                    print STDERR "DEBUG: Built-in execution of '$target': exit $builtin_exit\n" if $ENV{SMAK_DEBUG};

                    # Remove from queue
                    splice(@job_queue, $job_index, 1);

                    # Also remove from layer queue to keep them in sync
                    my $job_layer = $peek_job->{layer} // 0;
                    if ($job_layers[$job_layer]) {
                        @{$job_layers[$job_layer]} = grep { $_->{target} ne $target } @{$job_layers[$job_layer]};
                    }

                    # Restore worker to ready state (we didn't use it)
                    $worker_status{$ready_worker}{ready} = 1;

                    if ($builtin_exit == 0) {
                        # Success - mark complete
                        $completed_targets{$target} = 1;
                        $in_progress{$target} = "done";

                        # Tell scanner to watch this target for future changes
                        if ($scanner_socket) {
                            print $scanner_socket "WATCH:$target\n";
                            $scanner_socket->flush();
                        }

                        # Check composite targets
                        for my $comp_target (keys %pending_composite) {
                            my $comp = $pending_composite{$comp_target} or next;   # finished meanwhile
                            $comp->{deps} = [grep { $_ ne $target } @{$comp->{deps}}];

                            finish_composite($comp_target);
                        }

                        # Notify master
                        print $master_socket "JOB_COMPLETE $target 0\n" if $master_socket;
                        check_child_completion($target, 0);

                        # Check if all work is done
                        check_and_send_idle("builtin success");
                    } else {
                        # Failure: reported as make does; the build stops unless -k
                        $failed_targets{$target} = $builtin_exit;
                        $in_progress{$target} = "failed";
                        $max_exit_code = $builtin_exit if $builtin_exit > $max_exit_code;
                        print STDERR "$MKP: *** [" . job_err_target($peek_job) . "] Error $builtin_exit\n";
                        if (!$stop_requested && note_job_failure()) {
                            $stop_requested = 1;
                            @job_queue = ();
                            for my $comp_target (keys %pending_composite) {
                                $in_progress{$comp_target} = "failed";
                                $failed_targets{$comp_target} = $builtin_exit;
                            }
                            %pending_composite = ();
                            print STDERR "$MKP: *** Waiting for unfinished jobs....\n" if keys %running_jobs;
                            fail_all_child_relays($builtin_exit);
                        }
                        fail_dependent_composite_targets($target, $builtin_exit);
                        print $master_socket "JOB_COMPLETE $target $builtin_exit\n" if $master_socket;
                        check_child_completion($target, $builtin_exit);

                        # Check if all work is done (even on failure)
                        check_and_send_idle("builtin failure");
                    }

                    $j++;
                    next;  # Continue to next job
                }

                # Check if this command contains builtin commands that can be executed inline
                # Recursive make/smak calls are handled as builtins: the job-server forks
                # directly to process them (avoiding worker slot + shell process overhead)
                # Note: recursive make is ALWAYS handled in-process (even with --no-builtins)
                # because it's fundamental to make semantics, not an optimization
                if (is_recursive_make($peek_cmd) || (!$no_builtins && is_builtin_command($peek_cmd))) {
                    print STDERR "DEBUG: is_builtin_command=1 for cmd: $peek_cmd\n" if $ENV{SMAK_DEBUG};
                    # Parse the command into parts, preserving separators (&& or ; or newline)
                    # First split on newlines, then handle && and ; within each line
                    # BUT: keep 'cd /path && cmd' together (cd only affects its subprocess)
                    my @cmd_parts;
                    my @separators;  # '&&' or ';' before each part (empty for first)

                    for my $line (split(/\n/, $peek_cmd)) {
                        next unless $line =~ /\S/;

                        # Check if line starts with 'cd' (with optional @ or - prefix)
                        my $clean_line = $line;
                        $clean_line =~ s/^\s*[@+-]+//;
                        if ($clean_line =~ /^\s*cd\b/
                            || $clean_line =~ /\b(?:if|then|elif|else|fi|while|until|do|done|for|case|esac)\b/) {
                            # Keep the entire line together - cd && cmd must run as one,
                            # and `;`/`&&` inside if/for/while/case belong to the compound
                            if (@cmd_parts) {
                                push @separators, "\n";  # separate recipe lines
                            }
                            push @cmd_parts, $line;
                        } else {
                            # Split this line on && and ;
                            my @tokens = split_shell_list($line);
                            for my $i (0 .. $#tokens) {
                                if ($i % 2 == 0) {
                                    next unless $tokens[$i] =~ /\S/;
                                    if (@cmd_parts && $i == 0) {
                                        push @separators, "\n";  # separate recipe lines
                                    }
                                    push @cmd_parts, $tokens[$i];
                                } else {
                                    my $sep = $tokens[$i] =~ /&&/ ? '&&' : ';';
                                    push @separators, $sep;
                                }
                            }
                        }
                    }
                    # First part has no preceding separator
                    unshift @separators, '';

                    # Builtins run here must run where the job would (a relay's
                    # `mkdir -p obj; ... touch obj/x.o` made obj/ in our cwd)
                    my $inline_saved_dir;
                    my $inline_dir = $peek_job->{exec_dir} || $peek_job->{dir};
                    if ($inline_dir && $inline_dir ne '.') {
                        use Cwd 'getcwd';
                        $inline_saved_dir = getcwd();
                        chdir($inline_dir) or undef $inline_saved_dir;
                    }

                    my $all_expanded = 1;
                    my $builtin_forked = 0;  # Set when we fork for recursive make
                    my @remaining_parts;  # Parts that need worker dispatch
                    my @remaining_seps;   # Separators for remaining parts
                    # Echo the recipe once, just before the first part runs here.
                    my $echo_line = sub { echo_job_command($peek_job) };

                    for my $i (0 .. $#cmd_parts) {
                        my $cmd_part = $cmd_parts[$i];
                        my $separator = $separators[$i];
                        my $orig_cmd_part = $cmd_part;  # Keep original for remaining_parts
                        $cmd_part =~ s/^\s+|\s+$//g;
                        $cmd_part =~ s/^[@+-]+//;
                        next if $cmd_part eq 'true' || $cmd_part eq ':' || $cmd_part eq '';

                        # Normalize "cd dir && make/smak" to "make/smak -C dir"
                        $cmd_part = normalize_cd_make($cmd_part);

                        # Expand make variables ($(MAKE), $(MAKESILENT), etc.)
                        # so the command can be exec'd directly
                        $cmd_part = expand_vars($cmd_part);

                        # Check if it's a recursive smak/make call (with -C or -f)
                        if ($cmd_part =~ m{^(?:perl\s+)?(?:\.\.?/|/)?[\w/.-]*(?:smak(?:\.pl)?|make)(?:\s+-\S+)*\s+(?:-C|-f)\s+(\S+)}) {
                            # Recursive make - collect all remaining recursive make commands
                            # and fork each one separately for parallel execution
                            # Fork from the job-master's own directory (the
                            # child changes to exec_dir, which may be relative)
                            chdir($inline_saved_dir) if defined $inline_saved_dir;

                            # They run in order in one child, like the shell/make
                            # would: `$(MAKE) -C programs && ln -sf programs/lz4 .`
                            # must not link before the sub-make is done, and a
                            # failed sub-make stops the recipe.
                            my @recursive_cmds;
                            my @recursive_seps;  # separator before each command
                            for my $k ($i .. $#cmd_parts) {
                                my $c = $cmd_parts[$k];
                                $c =~ s/^\s+|\s+$//g;
                                $c =~ s/^[@+-]+//;
                                $c = normalize_cd_make($c);
                                $c = expand_vars($c);
                                next if $c eq '' || $c eq 'true' || $c eq ':';
                                push @recursive_cmds, $c;
                                push @recursive_seps, $k == $i ? '' : ($separators[$k] // '&&');
                            }
                            echo_job_command($peek_job);

                            my $exec_dir = $peek_job->{exec_dir} || $peek_job->{dir} || '.';
                            my $n_cmds = 1;
                            print STDERR "DEBUG: Recursive make builtin - forking a child for: " .
                                join(' && ', @recursive_cmds) . " (exec_dir=$exec_dir)\n" if $ENV{SMAK_DEBUG};

                            my $fork_ok = 1;
                            for my $child_cmds ([@recursive_cmds]) {
                                pipe(my $read_fh, my $write_fh) or do {
                                    warn "Warning: Cannot create pipe for recursive make: $!\n";
                                    $fork_ok = 0;
                                    last;
                                };

                                my $pid = fork();
                                if (!defined $pid) {
                                    warn "Warning: Cannot fork for recursive make: $!\n";
                                    close($read_fh);
                                    close($write_fh);
                                    $fork_ok = 0;
                                    last;
                                }

                                if ($pid == 0) {
                                    # Child process: execute single recursive make command
                                    close($read_fh);

                                    # Restore SIGINT so Ctrl-C works (job-master sets SIG_IGN)
                                    $SIG{INT} = 'DEFAULT';

                                    # Close inherited server sockets
                                    close($master_server) if $master_server;
                                    close($worker_server) if $worker_server;
                                    close($observer_server) if $observer_server;

                                    # SMAK_JOB_SERVER is already in the job-server's env
                                    # (set at startup), so forked children inherit it
                                    # automatically.  Just clear USR_SMAK_OPT so children
                                    # don't inherit the parent's -j flag.
                                    delete $ENV{USR_SMAK_OPT};

                                    # A relayed job runs with what its
                                    # sub-make exported
                                    set_job_env($peek_job->{env});

                                    # Change to exec_dir
                                    unless (chdir($exec_dir)) {
                                        warn "Cannot chdir to '$exec_dir': $!\n";
                                        print $write_fh "EXIT 1\n";
                                        close($write_fh);
                                        POSIX::_exit(1);
                                    }

                                    my $child_exit = 0;
                                    for my $ci (0 .. $#$child_cmds) {
                                    # `a ; b` runs b even if a failed; && and new lines stop
                                    last if $child_exit && $recursive_seps[$ci] ne ';';
                                    $child_exit = 0;
                                    my $child_cmd = unescape_dollars($child_cmds->[$ci]);
                                    # Try builtin first (rm, mkdir, echo, etc.)
                                    my $builtin_result = execute_builtin($child_cmd);
                                    if (defined $builtin_result) {
                                        $child_exit = $builtin_result;
                                    } else {
                                        # Fork+exec for external command
                                        my $cmd_pid = fork();
                                        if (!defined $cmd_pid) {
                                            $child_exit = 127;
                                        } elsif ($cmd_pid == 0) {
                                            # Grandchild: exec the command
                                            if ($child_cmd =~ /[|><;`\$&*?\\'"]/ || $child_cmd =~ /^\s*[A-Za-z_]\w*=|(?:^|\s)#/) {
                                                exec("/bin/sh", "-c", $child_cmd);
                                            } else {
                                                my @words;
                                                my $current = '';
                                                my ($in_sq, $in_dq) = (0, 0);
                                                for my $ch (split //, $child_cmd) {
                                                    if ($ch eq "'" && !$in_dq) { $in_sq = !$in_sq; }
                                                    elsif ($ch eq '"' && !$in_sq) { $in_dq = !$in_dq; }
                                                    elsif ($ch =~ /\s/ && !$in_sq && !$in_dq) {
                                                        push @words, $current if $current ne '';
                                                        $current = '';
                                                    } else { $current .= $ch; }
                                                }
                                                push @words, $current if $current ne '';
                                                { no warnings 'exec'; exec { $words[0] } @words; }
                                            }
                                            POSIX::_exit(127);
                                        } else {
                                            waitpid($cmd_pid, 0);
                                            if ($? == -1) {
                                                $child_exit = 127;
                                            } elsif ($? & 127) {
                                                $child_exit = 128 + ($? & 127);
                                            } else {
                                                $child_exit = $? >> 8;
                                            }
                                        }
                                    }
                                    }

                                    print $write_fh "EXIT $child_exit\n";
                                    close($write_fh);
                                    POSIX::_exit($child_exit);
                                }

                                # Parent: track this fork
                                close($write_fh);
                                $builtin_fork_pipes{"$read_fh"} = {
                                    pid => $pid,
                                    target => $target,
                                    pipe_fh => $read_fh,
                                    ($n_cmds > 1 ? (group => $target) : ()),
                                };
                                $select->add($read_fh);
                            }

                            if (!$fork_ok) {
                                delete $builtin_fork_groups{$target};
                                $all_expanded = 0;
                                last;
                            }

                            # Remove job from queue
                            splice(@job_queue, $job_index, 1);
                            my $job_layer = $peek_job->{layer} // 0;
                            if ($job_layers[$job_layer]) {
                                @{$job_layers[$job_layer]} = grep { $_->{target} ne $target } @{$job_layers[$job_layer]};
                            }

                            # Worker wasn't consumed - mark ready
                            $worker_status{$ready_worker}{ready} = 1;

                            # Mark target as in-progress via builtin fork
                            $in_progress{$target} = "builtin_fork";

                            $builtin_forked = 1;
                            last;  # Exit cmd_parts loop
                        } else {
                            # Not a recursive make call - check if it's a simple builtin
                            my @words = split(/\s+/, $cmd_part);
                            my $first_cmd = $words[0] || '';
                            if ($first_cmd =~ /^(rm|mkdir|echo|true|false|cd|:)$/ && $cmd_part !~ /[|><]/) {
                                # Execute builtin inline
                                print STDERR "DEBUG: Executing builtin inline: $cmd_part\n" if $ENV{SMAK_DEBUG};
                                my $result = execute_builtin(unescape_dollars($cmd_part), sub { $echo_line->($i) });
                                if (!defined $result) {
                                    # The builtin declined (needs a real shell): dispatch it.
                                    print STDERR "DEBUG: Builtin declined, needs dispatch: $cmd_part\n" if $ENV{SMAK_DEBUG};
                                    push @remaining_parts, $orig_cmd_part;
                                    push @remaining_seps, $separator;
                                    $all_expanded = 0;
                                    # Later parts must run after this one: hand them all to the worker.
                                    push @remaining_parts, @cmd_parts[$i + 1 .. $#cmd_parts];
                                    push @remaining_seps, @separators[$i + 1 .. $#separators];
                                    last;
                                } elsif ($result != 0) {
                                    # Builtin failed - check the NEXT separator to decide whether to continue
                                    # If next separator is ;, continue; if && or end of sequence, stop
                                    my $next_sep = ($i < $#cmd_parts) ? $separators[$i + 1] : '';
                                    print STDERR "DEBUG: Builtin failed with result $result, next_sep='$next_sep'\n" if $ENV{SMAK_DEBUG};
                                    if ($next_sep ne ';') {
                                        # && semantics or end of sequence: stop on failure
                                        $all_expanded = 0;
                                        last;
                                    }
                                    # ; semantics: continue to next part despite failure
                                }
                                # Builtin succeeded (or failed with ; separator) - continue to next part
                            } else {
                                # Not a builtin - needs worker dispatch
                                print STDERR "DEBUG: Non-builtin part needs dispatch: $cmd_part\n" if $ENV{SMAK_DEBUG};
                                push @remaining_parts, $orig_cmd_part;
                                push @remaining_seps, $separator;
                                $all_expanded = 0;
                                # Later parts must run after this one: hand them all to the worker.
                                push @remaining_parts, @cmd_parts[$i + 1 .. $#cmd_parts];
                                push @remaining_seps, @separators[$i + 1 .. $#separators];
                                last;
                            }
                        }
                    }

                    chdir($inline_saved_dir) if defined $inline_saved_dir;

                    # If we forked for a recursive make, skip to next job
                    if ($builtin_forked) {
                        $j++;
                        next;
                    }

                    print STDERR "DEBUG: all_expanded=$all_expanded remaining_parts=" . scalar(@remaining_parts) . " for '$target'\n" if $ENV{SMAK_DEBUG};
                    if ($all_expanded) {
                        # Remove from queue and mark complete
                        print STDERR "DEBUG: Marking '$target' complete via expansion\n" if $ENV{SMAK_DEBUG};
                        splice(@job_queue, $job_index, 1);

                        # Also remove from layer queue to keep them in sync
                        my $job_layer = $peek_job->{layer} // 0;
                        if ($job_layers[$job_layer]) {
                            @{$job_layers[$job_layer]} = grep { $_->{target} ne $target } @{$job_layers[$job_layer]};
                        }

                        $worker_status{$ready_worker}{ready} = 1;
                        $completed_targets{$target} = 1;
                        $in_progress{$target} = "done";
                        print $master_socket "JOB_COMPLETE $target 0\n" if $master_socket;
                        check_child_completion($target, 0);
                        $j++;
                        next;
                    }

                    # If we have remaining parts after executing builtins, update job command
                    if (@remaining_parts) {
                        # Reconstruct command preserving original separators
                        my $new_cmd = $remaining_parts[0];
                        for my $j (1 .. $#remaining_parts) {
                            my $sep = $remaining_seps[$j] || '&&';
                            $new_cmd .= $sep eq "\n" ? "\n" . $remaining_parts[$j]
                                                      : " $sep " . $remaining_parts[$j];
                        }
                        print STDERR "DEBUG: Updating job command to: $new_cmd\n" if $ENV{SMAK_DEBUG};
                        $job_queue[$job_index]{command} = $new_cmd;
                        # The precomputed split still holds the parts run above.
                        delete @{$job_queue[$job_index]}{qw(external_commands trailing_builtins)};
                    }
                }
                # Not a built-in - continue with normal worker dispatch
                print STDERR "DEBUG: Fell through is_builtin, continuing to worker dispatch for '$target'\n" if $ENV{SMAK_DEBUG};
            }

            print STDERR "DEBUG: About to dispatch '$target' to worker\n" if $ENV{SMAK_DEBUG};
            # Mark as dispatched IMMEDIATELY (before removing from queue) to prevent race
            my $task_id = $next_task_id++;
            $currently_dispatched{$target} = $task_id;
            print STDERR "DEBUG: Dispatched '$target' as task $task_id\n" if $ENV{SMAK_DEBUG};

            # Now safe to remove from queue
            $job = splice(@job_queue, $job_index, 1);

            # Also remove from layer queue to keep them in sync
            my $job_layer = $job->{layer} // 0;
            if ($job_layers[$job_layer]) {
                @{$job_layers[$job_layer]} = grep { $_->{target} ne $job->{target} } @{$job_layers[$job_layer]};
            }

            # Mark as in_progress IMMEDIATELY to prevent race conditions
            # Do this BEFORE sending to worker to ensure no duplicate dispatch
            $in_progress{$job->{target}} = $ready_worker;

            # Worker was already marked not ready at the top of the loop (line 8718)
            # ASSERTION: Check that no other worker has this task_id
            for my $w (@workers) {
                if ($w ne $ready_worker && exists $worker_status{$w}{task_id} && $worker_status{$w}{task_id} == $task_id) {
                    assert_or_die(0, "Worker collision! Task $task_id assigned to multiple workers");
                }
            }
            # Just set the task_id
            $worker_status{$ready_worker}{task_id} = $task_id;

            $running_jobs{$task_id} = {
                target => $job->{target},
                worker => $ready_worker,
                dir => $job->{dir},  # For verify
                exec_dir => $job->{exec_dir} || $job->{dir},  # For worker chdir
                command => $job->{command},
                siblings => $job->{siblings} || [],  # Multi-output siblings
                layer => $job->{layer},  # Track layer for completion checking
                locs => $job->{locs},  # recipe lines' places (error messages)
                env => $job->{env},    # kept for a retry
                pre_mtime => file_mtime($job->{target}),   # .DELETE_ON_ERROR
                started => 0,
                output => [],  # Capture output for error analysis
            };

	    $j++;

            # Send task to worker (use exec_dir for chdir)
            my $worker_dir = $job->{exec_dir} || $job->{dir};
            # Make dir relative to project root so sshfs-based remote workers can resolve it
            if (@ssh_hosts && $worker_dir =~ m{^/} && $project_root) {
                my $rel = $worker_dir;
                if ($rel =~ s{^\Q$project_root\E/?}{}) {
                    $worker_dir = $rel || '.';
                }
            }
            send_task_env($ready_worker, $job);
            print $ready_worker "TASK $task_id\n";
            print $ready_worker "DIR $worker_dir\n";

            # Send external commands using EXTERNAL_CMDS protocol
            # (properly handles cd && make as a single command unit)
            my @ext_cmds;
            my @builtins;
            if ($job->{external_commands}) {
                @ext_cmds = @{$job->{external_commands}};
                @builtins = $job->{trailing_builtins} ? @{$job->{trailing_builtins}} : ();
            } elsif ($job->{command} && $job->{command} =~ /\S/) {
                my ($ext_ref, $builtin_ref) = split_command_parts($job->{command});
                @ext_cmds = @$ext_ref;
                @builtins = @$builtin_ref;
            }

            my $cmds_tag = $dry_run_mode ? "EXTERNAL_CMDS_DRY" : "EXTERNAL_CMDS";
            print $ready_worker "$cmds_tag " . scalar(@ext_cmds) . "\n";
            for my $cmd (@ext_cmds) {
                print $ready_worker "$cmd\n";
            }
            print $ready_worker "TRAILING_BUILTINS " . scalar(@builtins) . "\n";
            for my $cmd (@builtins) {
                print $ready_worker "$cmd\n";
            }
            $ready_worker->flush();

            vprint "Dispatched task $task_id to worker\n";

	    # In dry-run mode, the worker will send the command as OUTPUT, so don't print it here
	    echo_job_command($job);

            broadcast_observers("DISPATCHED $task_id $job->{target}");

            if ($block) {
		wait_for_worker_done($ready_worker);
	    }

	    if (defined $do) {
		last if (1 == $do); # done for now
	    }
        }

        check_queue_state("dispatch_jobs end") if @job_queue;

	return $j;
    }

    # Main event loop
    my $idle_timeouts = 0;  # Count consecutive select timeouts with no activity
    # Note: $max_exit_code and $idle_sent are declared earlier for check_and_send_idle
    my $idle_since = undef; # Time when we became idle (for idle timeout)
    # Auto-rescan is now handled by the smak-scan background process

    while (1) {
        # Check if idle (nothing queued, nothing running, no pending composites)
        # pending_composite DOES matter - composite targets wait for dependencies to be submitted
        my $is_idle = (@job_queue == 0 && keys(%running_jobs) == 0 && keys(%pending_composite) == 0 && keys(%builtin_fork_pipes) == 0);

        # Track idle time for timeout
        if ($is_idle) {
            $idle_since //= Time::HiRes::time();
        } else {
            $idle_since = undef;
        }

        # Check idle timeout (only when no master connected - standalone mode)
        if ($is_idle && !defined($master_socket) && $job_server_idle_timeout > 0 && defined($idle_since)) {
            my $idle_duration = Time::HiRes::time() - $idle_since;
            if ($idle_duration >= $job_server_idle_timeout) {
                vprint "Idle timeout ($job_server_idle_timeout seconds). Job-master exiting.\n";
                my $local_link = ".smak.connect";
                unlink($local_link) if -l $local_link;
                unlink($port_file) if -f $port_file;
                last;
            }
        }

        # If idle and master connected, send IDLE notification (only once per idle period)
        if ($is_idle && defined($master_socket) && !$idle_sent) {
            # Clear spinner before going idle (skip in dry-run mode)
            print STDERR "\r  \r" unless $dry_run_mode || !-t STDERR;
            my $final_exit = $max_exit_code;
            if (!$final_exit && keys(%failed_targets)) {
                for my $target (keys %failed_targets) {
                    if ($failed_targets{$target} && $failed_targets{$target} > $final_exit) {
                        $final_exit = $failed_targets{$target};
                    }
                }
                $final_exit ||= 1;
            }
            my $idle_time = Time::HiRes::time();
            remove_intermediate_jobs($master_socket);   # make deletes them at its end
            print $master_socket "IDLE $final_exit $idle_time\n" if $master_socket;
            $master_socket->flush() if $master_socket;
            $idle_sent = 1;
        }

        # Reset idle_sent when we have work
        $idle_sent = 0 if !$is_idle;

        # Diagnostic: detect "stuck" state - jobs queued but nothing running and can't dispatch
        if (!$is_idle && keys(%running_jobs) == 0 && keys(%builtin_fork_pipes) == 0 && @job_queue > 0) {
            our $stuck_warned;
            if (!$stuck_warned && $ENV{SMAK_DEBUG}) {
                print STDERR "WARNING: Jobs queued (" . scalar(@job_queue) . ") but nothing running\n";
                print STDERR "  current_dispatch_layer=$current_dispatch_layer, max_dispatch_layer=$max_dispatch_layer\n";
                for my $i (0 .. ($#job_queue < 5 ? $#job_queue : 4)) {
                    my $j = $job_queue[$i];
                    print STDERR "  [$i] $j->{target} (layer " . ($j->{layer} // '?') . ")\n";
                }
                $stuck_warned = 1;
            }
        }

        # If idle and master disconnected (not via explicit detach), exit immediately
        # The idle timeout only applies when the server was explicitly detached (SIGHUP/detach cmd)
        if ($is_idle && !defined($master_socket) && !$explicitly_detached) {
            vprint "Idle and master disconnected. Job-master exiting.\n";
            my $local_link = ".smak.connect";
            unlink($local_link) if -l $local_link;
            unlink($port_file) if -f $port_file;
            last;
        }

        # In non-CLI mode (batch mode), detect if parent process died
        # When parent dies, getppid() returns 1 (init process)
        # Skip if explicitly detached (CLI 'detach' command) - server should linger
        if (getppid() == 1 && !defined($master_socket) && !$explicitly_detached) {
            print STDERR "Parent process died. Job-master cleaning up and exiting.\n";
            # Kill any running workers
            shutdown_workers();
            my $local_link = ".smak.connect";
            unlink($local_link) if -l $local_link;
            unlink($port_file) if -f $port_file;
            exit 1;
        }

        my @ready = $select->can_read(0.1);

        # A sub-make waiting for its jobs holds a worker (redis: build.sh ->
        # src -> deps -> hdr_histogram, jemalloc: all 4 workers ran sub-makes
        # whose jobs then had no worker). As GNU make gives every sub-make
        # an implicit job slot, keep -jN workers free of connected sub-makes.
        if (@job_queue && @child_sockets && !@ssh_hosts && !$ssh_host && !$dry_run_mode) {
            my $want = $base_workers + scalar(@child_sockets);
            my $cap = 8 * $base_workers + 8;
            if ($base_workers + $extra_workers < $want && $base_workers + $extra_workers < $cap) {
                my $worker_port = $worker_server->sockport();
                my $pid = fork();
                if (defined $pid && $pid == 0) {
                    $ENV{SMAK_EXTRA_WORKER} = 1;
                    { no warnings 'exec'; exec($worker_script, "127.0.0.1:$worker_port"); }
                    POSIX::_exit(127);
                }
                if (defined $pid) {
                    $extra_workers++;
                    print STDERR "Added a worker for blocked sub-makes (" . scalar(@child_sockets)
                        . " waiting, " . ($base_workers + $extra_workers) . " workers)\n" if $ENV{SMAK_DEBUG};
                }
            }
        }

        # Handle SIGHUP: detach from connected master/CLI client
        if ($hup_received) {
            $hup_received = 0;
            if (defined($master_socket)) {
                vprint "SIGHUP received. Detaching from CLI client.\n";
                $explicitly_detached = 1;
                detach_stdio();
                my $old = $master_socket;
                $select->remove($master_socket);
                close($master_socket);
                $watch_client = undef if $watch_client && $watch_client == $old;
                $master_socket = undef;
                restore_output_from_master();
                @ready = grep { $_ != $old } @ready;
            }
        }

        # On select timeout (nothing ready), do consistency check
        if (@ready == 0) {
            $idle_timeouts++;

            # Report queue state and check for deadlocks
            check_queue_state("intermittent check");

            # CATCH-ALL: If nothing queued, nothing running, and no pending composites - we're done
            check_and_send_idle("intermittent catch-all");

            # Try to dispatch queued jobs if workers are available
            if (@job_queue > 0) {
                my $ready_workers = 0;
                for my $w (@workers) {
                    $ready_workers++ if $worker_status{$w}{ready};
                }
                if ($ready_workers > 0) {
                    dispatch_jobs();
                }

                # After dispatch attempt: if nothing is running and we have ready workers,
                # but jobs couldn't be dispatched, we're effectively idle (stuck or done)
                # Recount ready workers after dispatch (some may have been assigned jobs)
                $ready_workers = 0;
                for my $w (@workers) {
                    $ready_workers++ if $worker_status{$w}{ready};
                }
                # Only send IDLE if BOTH running_jobs AND job_queue are empty
                # Jobs in queue might be waiting for dependencies that haven't completed yet
                my $pending_composites = scalar(keys %pending_composite);
                if (keys(%running_jobs) == 0 && @job_queue == 0 && $pending_composites == 0 &&
                    keys(%builtin_fork_pipes) == 0 &&
                    $ready_workers > 0 && !$idle_sent && $master_socket) {
                    my $final_exit = $max_exit_code;
                    if (!$final_exit && keys(%failed_targets)) {
                        for my $t (keys %failed_targets) {
                            $final_exit = $failed_targets{$t} if $failed_targets{$t} > $final_exit;
                        }
                        $final_exit ||= 1;
                    }
                    my $idle_time = Time::HiRes::time();
                    remove_intermediate_jobs($master_socket);   # make deletes them at its end
                    print $master_socket "IDLE $final_exit $idle_time\n";
                    $master_socket->flush();
                    $idle_sent = 1;
                    print STDERR "DEBUG: Sent IDLE - no jobs queued, nothing running, no pending composites\n" if $ENV{SMAK_DEBUG};
                }
            }

            # Check all worker sockets for pending messages
            for my $worker (@workers) {
                $worker->blocking(0);
                while (my $line = <$worker>) {
                    chomp $line;
                    vprint "Timeout check: processing pending message: $line\n";

                    # Process the message inline (same logic as main event loop)
                    if ($line eq 'READY') {
                        $worker_status{$worker}{ready} = 1;
                        my $dispatched = dispatch_jobs(1);  # Try to dispatch one job
                        if ($dispatched) {
                            vprint "Worker received job (consistency check)\n";
                        } else {
                            vprint "Worker ready\n";
                            # Worker is ready but no work to give - check if we're all done
                            check_and_send_idle("timeout READY");
                        }

                    } elsif ($line =~ /^IDLE(?: ([\d.]+))?$/) {
                        # Worker sending periodic IDLE heartbeat with timestamp - confirms it's truly idle
                        my $idle_time = $1 // Time::HiRes::time();
                        # Only mark ready if worker doesn't have an active task
                        my $task_id = $worker_status{$worker}{task_id};
                        if (!$task_id || !exists $running_jobs{$task_id}) {
                            $worker_status{$worker}{ready} = 1;
                            $worker_status{$worker}{idle_since} = $idle_time;
                        }
                        # Check if all workers are idle and no work remains
                        check_and_send_idle("timeout worker IDLE");

                    } elsif ($line =~ /^TASK_START (\d+)$/) {
                        my $task_id = $1;
                        if (exists $running_jobs{$task_id}) {
                            $running_jobs{$task_id}{started} = 1;
                        }
                        print STDERR "Task $task_id started\n" if $ENV{SMAK_DEBUG};

                    } elsif ($line =~ /^TASK_END (\d+) (\d+)$/) {
                        my ($task_id, $exit_code) = ($1, $2);
                        my $job = $running_jobs{$task_id};

                        delete $running_jobs{$task_id};

                        my $task_handled_successfully = 0;  # Track if we handled this task as successful

                        if ($exit_code == 0 && $job->{target}) {
                            # Check if this looks like a phony target (doesn't produce a file)
                            # Phony targets typically have no extension or are common make targets
                            my $target = $job->{target};
                            my $looks_like_file = $target =~ /\.[a-zA-Z0-9]+$/ ||  # has extension
                                                  $target =~ /\// ||                # has path separator
                                                  $target =~ /^lib.*\.a$/ ||        # library file
                                                  $target =~ /^.*\.so(\.\d+)*$/;    # shared library

                            # Common phony targets that don't produce files
                            my $is_common_phony = $target =~ /^(all|clean|install|test|check|depend|dist|
                                                                distclean|maintainer-clean|mostlyclean|
                                                                cmake_check_build_system|help|list|
                                                                package|preinstall|rebuild_cache|edit_cache)$/x;

                            # CMake-style phony targets: *.dir/all, *.dir/depend, *.dir/build, */all, */clean
                            my $is_cmake_phony = $target =~ m{/(all|clean|depend|build|fast|rule)$};

                            # touch_nocreate commands don't create files, just touch existing ones
                            my $is_touch_nocreate = $job->{command} && $job->{command} =~ /touch_nocreate/;

                            # Check if target is explicitly marked as phony in Makefile
                            my $is_phony = $is_common_phony || $is_cmake_phony || $is_touch_nocreate || exists $pseudo_deps{"$makefile\t$target"};

                            # Only verify file existence for targets that look like real files
                            # Skip verification in dry-run mode since files aren't actually created
                            my $should_verify = $looks_like_file && !$is_phony && !$dry_run_mode;

                            if (!$should_verify || verify_target_exists($job->{target}, $job->{dir})) {
                                # Only mark non-phony targets as complete
                                # Phony targets should always run, never be cached
                                if (!$is_phony) {
                                    $completed_targets{$job->{target}} = 1;
                                    $in_progress{$job->{target}} = "done";

                                    # Tell scanner to watch this target for future changes
                                    if ($scanner_socket) {
                                        print $scanner_socket "WATCH:$job->{target}\n";
                                        $scanner_socket->flush();
                                    }

                                    # Execute post-build hook if defined for this target
                                    if (exists $post_build{$job->{target}}) {
                                        my $post_cmd = $post_build{$job->{target}};
                                        warn "DEBUG: Running post-build for '$job->{target}': $post_cmd\n" if $ENV{SMAK_DEBUG};
                                        my $post_exit = execute_builtin($post_cmd);
                                        if (!defined $post_exit) {
                                            # Not a builtin, run as shell command
                                            $post_exit = system($post_cmd);
                                        }
                                        if ($post_exit != 0) {
                                            warn "Post-build hook failed for $job->{target}: $post_cmd\n";
                                        }
                                    }

                                    # If this job has siblings (multi-output pattern rule), mark them as complete too
                                    # Siblings can come from $job->{siblings} OR from compound target name (a&b format)
                                    my @siblings_to_mark;
                                    if ($job->{siblings} && @{$job->{siblings}} > 1) {
                                        @siblings_to_mark = @{$job->{siblings}};
                                    } elsif ($job->{target} =~ /&/) {
                                        # Compound target name encodes siblings: parse.cc&parse.h
                                        @siblings_to_mark = split(/&/, $job->{target});
                                    }
                                    if (@siblings_to_mark > 1) {
                                        for my $sibling (@siblings_to_mark) {
                                            next if $sibling eq $job->{target};  # Don't double-mark self
                                            $completed_targets{$sibling} = 1;
                                            $in_progress{$sibling} = "done";
                                            # Also tell scanner to watch siblings
                                            if ($scanner_socket) {
                                                print $scanner_socket "WATCH:$sibling\n";
                                                $scanner_socket->flush();
                                            }
                                            warn "DEBUG: Marking sibling '$sibling' as complete (created with '$job->{target}')\n" if $ENV{SMAK_DEBUG};
                                        }
                                    }
                                } else {
                                    # For phony targets, remove from in_progress entirely
                                    # This allows them to be queued again on next request
                                    delete $in_progress{$job->{target}};
                                    # But track that they ran this session for dependency checking
                                    $phony_ran_this_session{$job->{target}} = 1;
                                }
                                print STDERR "Task $task_id completed successfully: $job->{target}" .
                                             ($is_phony ? " (phony, removed from tracking)" : "") . "\n" if $ENV{SMAK_DEBUG};
                                $task_handled_successfully = 1;
                            } else {
                                # GNU make does not require a recipe to create its target
                                # (e.g. a sub-make driver `inner:` that writes inner.txt).
                                warn "smak: '$job->{target}' was not created by its recipe\n" if $ENV{SMAK_DEBUG};
                                $completed_targets{$job->{target}} = 1;
                                $in_progress{$job->{target}} = "done";
                                $task_handled_successfully = 1;
                            }
                        }

                        # Handle successful completion
                        if ($task_handled_successfully || ($exit_code == 0 && $job->{target} && $completed_targets{$job->{target}})) {
                            # ASSERTION: Verify successful job produced a valid target
                            # Only run expensive checks when debugging enabled (to avoid performance impact)
                            if (ASSERTIONS_ENABLED && $ENV{SMAK_DEBUG}) {
                                my $target = $job->{target};

                                # Check if this is a phony target
                                my $is_phony_target = 0;

                                # 1. Check .PHONY declarations in pseudo_deps
                                my $phony_key = "$makefile\t.PHONY";
                                if (exists $pseudo_deps{$phony_key}) {
                                    my @phony_targets = @{$pseudo_deps{$phony_key}};
                                    $is_phony_target = 1 if grep { $_ eq $target } @phony_targets;
                                }

                                # 2. Check for common phony target names
                                if (!$is_phony_target && is_conventional_phony($target)) {
                                    $is_phony_target = 1;
                                }

                                # 3. Check for automake-style phony targets (clean-*, install-*, mostlyclean-*, etc.)
                                if (!$is_phony_target && $target =~ /^(clean|install|uninstall|mostlyclean|distclean|maintainer-clean)-/) {
                                    $is_phony_target = 1;
                                }

                                # 4. Check for CMake-style phony targets (*.dir/all, */build, */depend, etc.)
                                if (!$is_phony_target && $target =~ m{/(all|clean|depend|build|fast|rule)$}) {
                                    $is_phony_target = 1;
                                }

                                # 5. Check pseudo_rule as fallback
                                if (!$is_phony_target) {
                                    for my $key (keys %pseudo_rule) {
                                        if ($key =~ /\t\Q$target\E$/) {
                                            $is_phony_target = 1;
                                            last;
                                        }
                                    }
                                }

                                if (!$is_phony_target && !$dry_run_mode) {
                                    # Target file must exist (skip in dry-run since files aren't created)
                                    # Use verify_target_exists which handles compound targets (x&y)
                                    if (!verify_target_exists($target, $job->{dir})) {
                                        assert_or_die(0, "Target '$target' marked as successfully built but file(s) do not exist");
                                    }

                                    # Skip mtime checking for compound targets - too complex
                                    next if $target =~ /&/;

                                    # Get all dependencies for this target (excluding order-only deps)
                                    # Since we don't have makefile in job hash, search all keys that end with this target
                                    my @deps;

                                    # Check fixed deps - search all keys
                                    for my $key (keys %fixed_deps) {
                                        if ($key =~ /\t\Q$target\E$/) {
                                            my $deps_ref = $fixed_deps{$key};
                                            if (ref($deps_ref) eq 'ARRAY') {
                                                push @deps, @$deps_ref;
                                            } else {
                                                push @deps, split /\s+/, $deps_ref;
                                            }
                                        }
                                    }

                                    # Check pseudo deps - search all keys
                                    for my $key (keys %pseudo_deps) {
                                        if ($key =~ /\t\Q$target\E$/) {
                                            my $deps_ref = $pseudo_deps{$key};
                                            if (ref($deps_ref) eq 'ARRAY') {
                                                push @deps, @$deps_ref;
                                            } else {
                                                push @deps, split /\s+/, $deps_ref;
                                            }
                                        }
                                    }

                                    # Verify target is newer than all dependencies
                                    my $target_path = $target =~ m{^/} ? $target : "$job->{dir}/$target";
                                    my $target_mtime = (stat($target_path))[9];
                                    for my $dep (@deps) {
                                        next if $dep eq '';  # Skip empty deps
                                        my $dep_path = $dep =~ m{^/} ? $dep : "$job->{dir}/$dep";
                                        if (-e $dep_path) {
                                            my $dep_mtime = (stat($dep_path))[9];
                                            if ($target_mtime < $dep_mtime) {
                                                assert_or_die(0,
                                                    "Target '$target' (mtime=$target_mtime) is older than dependency '$dep' (mtime=$dep_mtime) after successful build"
                                                );
                                            }
                                        }
                                    }
                                }
                            }

                            # Clear from stale cache after successful build
                            if (exists $stale_targets_cache{$job->{target}}) {
                                delete $stale_targets_cache{$job->{target}};
                                warn "DEBUG[" . __LINE__ . "]: Cleared '$job->{target}' from stale cache after successful build\n" if $ENV{SMAK_DEBUG};
                            }

                            # Check composite targets
                            for my $comp_target (keys %pending_composite) {
                                my $comp = $pending_composite{$comp_target} or next;   # finished meanwhile
                                $comp->{deps} = [grep { $_ ne $job->{target} } @{$comp->{deps}}];

                                finish_composite($comp_target);
                            }
                        } else {
                            # Check if we should auto-retry this target
                            my $should_retry = 0;
                            my $retry_reason = "";

                            print STDERR "DEBUG: Checking auto-retry for target '$job->{target}' (exit code $exit_code)\n" if $ENV{SMAK_DEBUG};
                            print STDERR "DEBUG: Auto-retry patterns: " . join(", ", @auto_retry_patterns) . "\n" if $ENV{SMAK_DEBUG};

                            my $retry_count = $retry_counts{$job->{target}} || 0;
                            if ($job->{target} && $retry_count < $max_retries) {  # Check against max_retries
                                # Analyze captured output for retryable errors
                                my @output = $job->{output} ? @{$job->{output}} : ();
                                print STDERR "DEBUG: Captured output has " . scalar(@output) . " lines\n";

                                for my $line (@output) {
                                    # Strip "ERROR: " prefix if present (we add this when capturing)
                                    my $clean_line = $line;
                                    $clean_line =~ s/^ERROR:\s*//;

                                    # Strip ANSI color codes and formatting (bold, underline, etc.)
                                    $clean_line =~ s/\x1b\[[0-9;]*[a-zA-Z]//g;  # \x1b format
                                    $clean_line =~ s/\033\[[0-9;]*[a-zA-Z]//g;  # \033 format (octal)

                                    # Check for "No such file or directory" errors
                                    if ($clean_line =~ /(fatal error|error):\s+(.+?):\s+No such file or directory/i) {
                                        my $missing_file = $2;
                                        $missing_file =~ s/^\s+|\s+$//g;  # Trim whitespace

                                        print STDERR "Auto-retry: detected missing file '$missing_file' for target '$job->{target}'\n" if $ENV{SMAK_DEBUG};

                                        # Check if file exists now (race condition resolved)
                                        my $file_path = $missing_file =~ m{^/} ? $missing_file : "$job->{dir}/$missing_file";
                                        if (-f $file_path) {
                                            $should_retry = 1;
                                            $retry_reason = "file '$missing_file' exists now (race condition)";
                                            print STDERR "Auto-retry: will retry because $retry_reason\n" if $ENV{SMAK_DEBUG};
                                            last;
                                        }

                                        # Check if the missing file matches auto-retry patterns
                                        if (!$should_retry && @auto_retry_patterns) {
                                            for my $pattern (@auto_retry_patterns) {
                                                # Convert glob pattern to regex
                                                my $regex = $pattern;
                                                $regex =~ s/\./\\./g;  # Escape dots
                                                $regex =~ s/\*/[^\/]*/g;  # * matches non-slash chars
                                                $regex =~ s/\?/./g;     # ? matches single char
                                                if ($missing_file =~ /^$regex$/ || $missing_file =~ /$regex$/) {
                                                    $should_retry = 1;
                                                    $retry_reason = "missing file '$missing_file' matches pattern '$pattern'";
                                                    print STDERR "Auto-retry: will retry because $retry_reason\n" if $ENV{SMAK_DEBUG};
                                                    last;
                                                }
                                            }
                                        }

                                        last if $should_retry;  # Found a retryable error
                                    }

                                    # Check for linker "cannot find" errors (e.g., "ld: cannot find parse.o")
                                    if (!$should_retry && $clean_line =~ /(?:ld|collect2|link).*:\s*cannot find\s+(.+?)(?:\s*:|$)/i) {
                                        my $missing_file = $1;
                                        $missing_file =~ s/^\s+|\s+$//g;  # Trim whitespace
                                        $missing_file =~ s/^-l//;  # Remove -l prefix if it's a library

                                        print STDERR "Auto-retry: detected linker missing file '$missing_file' for target '$job->{target}'\n" if $ENV{SMAK_DEBUG};

                                        # Try to unblock the missing file if it's stuck in queue
                                        # Clear it from failed state and in_progress so it can be retried
                                        my $was_blocked = 0;
                                        if (exists $failed_targets{$missing_file}) {
                                            print STDERR "Auto-retry: clearing failed state for '$missing_file' to allow rebuild\n" if $ENV{SMAK_DEBUG};
                                            delete $failed_targets{$missing_file};
                                            $was_blocked = 1;
                                        }
                                        if (exists $in_progress{$missing_file}) {
                                            print STDERR "Auto-retry: clearing in_progress state for '$missing_file' (was: $in_progress{$missing_file})\n" if $ENV{SMAK_DEBUG};
                                            delete $in_progress{$missing_file};
                                            $was_blocked = 1;
                                        }

                                        # Also check if the source file (.cc for .o) is stuck
                                        if ($missing_file =~ /^(.+)\.o$/) {
                                            my $base = $1;
                                            for my $ext ('.cc', '.cpp', '.c', '.C') {
                                                my $source = "$base$ext";
                                                if (exists $in_progress{$source}) {
                                                    print STDERR "Auto-retry: clearing in_progress state for source '$source' (was: $in_progress{$source})\n" if $ENV{SMAK_DEBUG};
                                                    delete $in_progress{$source};
                                                    $was_blocked = 1;
                                                }
                                                if (exists $failed_targets{$source}) {
                                                    print STDERR "Auto-retry: clearing failed state for source '$source'\n" if $ENV{SMAK_DEBUG};
                                                    delete $failed_targets{$source};
                                                    $was_blocked = 1;
                                                }
                                            }
                                        }

                                        # Don't dispatch immediately - this can cause race conditions
                                        # Instead, mark that we need to build this dependency after all jobs complete
                                        if ($was_blocked) {
                                            print STDERR "Auto-retry: unblocked '$missing_file', will build after current jobs complete\n" if $ENV{SMAK_DEBUG};
                                        }

                                        # Retry for linker errors - likely a parallel build race condition
                                        # The missing file might be queued or building in another worker
                                        $should_retry = 1;
                                        $retry_reason = "linker missing file '$missing_file' (likely parallel build race)";
                                        print STDERR "Auto-retry: will retry because $retry_reason\n" if $ENV{SMAK_DEBUG};
                                        last;
                                    }
                                }

                                # If no intelligent retry detected, fall back to target pattern matching
                                if (!$should_retry && @auto_retry_patterns) {
                                    for my $pattern (@auto_retry_patterns) {
                                        # Convert glob pattern to regex
                                        my $regex = $pattern;
                                        $regex =~ s/\./\\./g;  # Escape dots
                                        $regex =~ s/\*/[^\/]*/g;  # * matches non-slash chars
                                        $regex =~ s/\?/./g;     # ? matches single char
                                        if ($job->{target} =~ /^$regex$/ || $job->{target} =~ /$regex$/) {
                                            $should_retry = 1;
                                            $retry_reason = "matches pattern '$pattern'";
                                            last;
                                        }
                                    }
                                }
                            }

                            if ($should_retry) {
                                # Retry this target
                                $retry_counts{$job->{target}}++;
                                print STDERR "Task $task_id FAILED: $job->{target} (exit code $exit_code) - AUTO-RETRYING ($retry_reason, attempt " . $retry_counts{$job->{target}} . ")\n";

                                # Clear from failed targets so it can be rebuilt
                                delete $failed_targets{$job->{target}};
                                delete $in_progress{$job->{target}};

                                # Check if target is already queued to prevent duplicates
                                my $already_queued = 0;
                                for my $queued_job (@job_queue) {
                                    if ($queued_job->{target} eq $job->{target}) {
                                        $already_queued = 1;
                                        print STDERR "Auto-retry: target '$job->{target}' already in queue, skipping duplicate\n" if $ENV{SMAK_DEBUG};
                                        last;
                                    }
                                }

                                # Re-queue the target only if not already queued
                                if (!$already_queued) {
                                    # Use original layer for retry (preserved in job hash)
                                    my $retry_layer = $job->{layer} // 0;
                                    my $retry_job = {
                                        target => $job->{target},
                                        dir => $job->{dir},
                                        exec_dir => $job->{exec_dir} || $job->{dir},
                                        command => $job->{command},
                                        silent => $job->{silent} || 0,
                                        layer => $retry_layer,
                                        env => $job->{env},
                                    };
                                    add_job_to_layer($retry_job, $retry_layer);
                                    print STDERR "Auto-retry: re-queued '$job->{target}' to layer $retry_layer for retry\n" if $ENV{SMAK_DEBUG};
                                }

                                # Don't dispatch immediately - let dependencies build first
                                # The normal job dispatch cycle will handle it when dependencies are ready
                            } else {
                                # No retry - mark as failed
                                if ($job->{target}) {
                                    $in_progress{$job->{target}} = "failed";
                                    $failed_targets{$job->{target}} = $exit_code;
                                    $max_exit_code = $exit_code if $exit_code > $max_exit_code;
                                }
                                print STDERR "Task $task_id FAILED: $job->{target} (exit code $exit_code)\n" if $ENV{SMAK_DEBUG};

                                # Stop on failure unless keep_going is set
                                if (!$stop_requested && note_job_failure()) {
                                    $stop_requested = 1;
                                    @job_queue = ();  # Clear job queue
                                    # Silently fail all pending composite targets (don't notify client)
                                    for my $comp_target (keys %pending_composite) {
                                        $in_progress{$comp_target} = "failed";
                                        $failed_targets{$comp_target} = $exit_code;
                                    }
                                    %pending_composite = ();
                                    print STDERR "$MKP: *** [" . job_err_target($job) . "] Error $exit_code\n"
                                    . delete_on_error($job->{target}, undef, $job->{pre_mtime});
                                    # make waits for the jobs still running before it stops
                                    print STDERR "$MKP: *** Waiting for unfinished jobs....\n" if grep { $_ ne $task_id } keys %running_jobs;
                                    fail_all_child_relays($exit_code);
                                } elsif (!$stop_requested) {
                                    # -k: the failure is reported and the build goes on
                                    print STDERR "$MKP: *** [" . job_err_target($job) . "] Error $exit_code\n"
                                    . delete_on_error($job->{target}, undef, $job->{pre_mtime});
                                }

                                # Check if this failed task is a dependency of any composite target
                                # (skip if we're stopping - no need to cascade failures)
                                if (!$stop_requested) {
                                    fail_dependent_composite_targets($job->{target}, $exit_code);
                                }
                            }
                        }

                        print $master_socket "JOB_COMPLETE $job->{target} $exit_code\n" if $master_socket;
                        check_child_completion($job->{target}, $exit_code);

                        # Track progress for deferral deadlock detection
                        if ($exit_code == 0) {
                            $deferred_progress++;

                            # Learn: if this completed target unblocks any deferred jobs,
                            # record the ordering so future builds don't defer
                            my $completed = $job->{target};
                            for my $dt (keys %deferred_deps) {
                                my $dep = $deferred_deps{$dt}{dep};
                                if ($dep eq $completed) {
                                    $learned_dep_orderings{$dep} = $completed;
                                    print STDERR "Learned ordering: '$dt' depends on '$dep' (produced by '$completed')\n" if $ENV{SMAK_DEBUG};
                                    delete $deferred_deps{$dt};
                                }
                            }
                        }

                        # Clean up dispatch tracking
                        delete $currently_dispatched{$job->{target}} if exists $currently_dispatched{$job->{target}};

                        # Check if this was the last job - send IDLE immediately if so
                        check_and_send_idle("timeout TASK_END");

                    } elsif ($line =~ /^OUTPUT (.*)$/) {
                        warn "CONSISTENCY-CHECK: Got OUTPUT: $1\n" if $ENV{SMAK_DEBUG};
                        print $master_socket "OUTPUT $1\n" if $master_socket;
                        $master_socket->flush() if $master_socket;
                    } elsif ($line =~ /^ERROR (.*)$/) {
                        print $master_socket "ERROR $1\n" if $master_socket;
                        $master_socket->flush() if $master_socket;
                    } elsif ($line =~ /^WARN (.*)$/) {
                        print $master_socket "WARN $1\n" if $master_socket;
                        $master_socket->flush() if $master_socket;
                    }
                }
                $worker->blocking(1);
            }

            # Dispatch any queued jobs to newly freed workers before deadlock check
            # (pending messages may have completed jobs and freed workers)
            if (@job_queue > 0) {
                my $ready_workers = 0;
                for my $w (@workers) {
                    $ready_workers++ if $worker_status{$w}{ready};
                }
                if ($ready_workers > 0) {
                    dispatch_jobs();
                }
            }

            # Auto-rescan is now handled by the smak-scan background process
            # which sends events via scanner_socket using the FUSE protocol
        }

        # Reset timeout counter when we have activity
        $idle_timeouts = 0 if @ready;

        for my $socket (@ready) {
            if ($socket == $master_server) {
                # New connection on master port - could be master or child smak
                my $new_conn = $master_server->accept();
                if ($new_conn) {
                    $new_conn->autoflush(1);

                    # Read first line to determine connection type
                    my $first_line = <$new_conn>;
                    if (!defined $first_line) {
                        close($new_conn);
                        next;
                    }
                    chomp $first_line;

                    if ($first_line eq 'CHILD_CONNECT') {
                        # Child smak connecting - add to child sockets, keep master intact
                        print STDERR "Child smak connecting\n" if $ENV{SMAK_DEBUG};
                        $select->add($new_conn);
                        push @child_sockets, $new_conn;
                        print $new_conn "CHILD_READY\n";
                        $new_conn->flush();
                        print STDERR "Child smak ready, sent CHILD_READY\n" if $ENV{SMAK_DEBUG};
                    } elsif ($first_line eq 'SHUTDOWN') {
                        # Remote shutdown request (from kill_old_js or similar)
                        print STDERR "Remote SHUTDOWN request received\n" if $ENV{SMAK_DEBUG};
                        # Send ack, then shut down
                        for my $worker (@workers) {
                            print $worker "SHUTDOWN\n";
                        }
                        for my $worker (@workers) {
                            close($worker);
                        }
                        print $new_conn "OK\n";
                        close($new_conn);
                        remove_connect_files();
                        exit(0);
                    } else {
                        # Regular master connecting - replace old master
                        if ($master_socket) {
                            print STDERR "New master connecting, closing old connection\n" if $ENV{SMAK_DEBUG};
                            $select->remove($master_socket);
                            close($master_socket);
                        }
                        $master_socket = $new_conn;
                        $select->add($master_socket);
                        print STDERR "New master connected\n" if $ENV{SMAK_DEBUG};
                        # A later master (smak-attach, a reconnecting smak) is not
                        # the process whose terminal we inherited: send it our output.
                        forward_output_to_master();

                        # First line was environment data, process it
                        %worker_env = ();
                        if ($first_line =~ /^ENV (\w+)=(.*)$/) {
                            $worker_env{$1} = $2;
                        }
                        # Continue reading environment
                        while (my $line = <$master_socket>) {
                            chomp $line;
                            last if $line eq 'ENV_END';
                            if ($line =~ /^ENV (\w+)=(.*)$/) {
                                $worker_env{$1} = $2;
                            }
                        }
                        print $master_socket "JOBSERVER_WORKERS_READY\n";
                        print STDERR "New master ready\n" if $ENV{SMAK_DEBUG};

                        # Check queue state before dispatching
                        check_queue_state("master reconnect");

                        # Dispatch any queued jobs that may have been waiting
                        dispatch_jobs();
                    }
                }

            } elsif (defined $master_socket && $socket == $master_socket) {
                # Master sent us something - read ALL available messages before continuing
                # This prevents race conditions where the second SUBMIT_JOB isn't processed
                # before we send IDLE after the first job completes
                $socket->blocking(0);

              MASTER_READ:
                while (1) {
                    my $line = <$socket>;
                    unless (defined $line) {
                        # Check if socket has no data yet (non-blocking) or is truly disconnected
                        if ($!{EAGAIN} || $!{EWOULDBLOCK}) {
                            # No more data right now - break to continue with select loop
                            last MASTER_READ;
                        }
                        # Master actually disconnected - clean up silently
                        $select->remove($master_socket);
                        close($master_socket);
                        # Clear watch client if this was the watching client
                        $watch_client = undef if $watch_client && $watch_client == $master_socket;
                        $master_socket = undef;
                        restore_output_from_master();
                        $socket->blocking(1);
                        last MASTER_READ;
                    }
                    chomp $line;

                if ($line eq 'SHUTDOWN') {
                    print STDERR "Shutdown requested by master.\n" if $ENV{SMAK_DEBUG} || $ENV{SMAK_VERBOSE};
                    shutdown_workers();
                    remove_connect_files();
                    print $master_socket "SHUTDOWN_ACK\n";
                    exit 0;

                } elsif ($line eq 'DETACH') {
                    # CLI requested explicit detach - linger for reconnection
                    vprint "Detach requested by master. Will linger for idle timeout.\n";
                    $explicitly_detached = 1;
                    detach_stdio();

                } elsif ($line eq 'DEFAULT_TARGET') {
                    # Attached CLIs (smak-attach) have not parsed the makefile.
                    print $master_socket "DEFAULT_TARGET " . ($default_target // '') . "\n";
                    $master_socket->flush();

                } elsif ($line eq 'STATUS') {
                    # Report job-master status for debugging
                    my $queue_size = scalar(@job_queue);
                    my $running_count = keys(%running_jobs);
                    my $completed_count = keys(%completed_targets);
                    my $failed_count = keys(%failed_targets);
                    my $in_progress_count = keys(%in_progress);
                    my $pending_composite_count = keys(%pending_composite);

                    print $master_socket "STATUS_START\n";
                    print $master_socket "=== Job-Master Status ===\n";
                    print $master_socket "Queue: $queue_size jobs\n";
                    print $master_socket "Running: $running_count jobs\n";
                    print $master_socket "Completed: $completed_count targets\n";
                    print $master_socket "Failed: $failed_count targets\n";
                    print $master_socket "In-progress: $in_progress_count\n";
                    print $master_socket "Pending composite: $pending_composite_count\n";

                    # Show running job details
                    if ($running_count > 0) {
                        print $master_socket "Running jobs:\n";
                        for my $task_id (sort { $a <=> $b } keys %running_jobs) {
                            my $job = $running_jobs{$task_id};
                            print $master_socket "  [$task_id] $job->{target}\n";
                        }
                    }

                    # Show failed targets
                    if ($failed_count > 0) {
                        print $master_socket "Failed targets:\n";
                        for my $target (sort keys %failed_targets) {
                            print $master_socket "  $target (exit=$failed_targets{$target})\n";
                        }
                    }

                    # Show worker status
                    my $ready_workers = 0;
                    my $busy_workers = 0;
                    for my $w (@workers) {
                        if ($worker_status{$w}{ready}) {
                            $ready_workers++;
                        } else {
                            $busy_workers++;
                        }
                    }
                    print $master_socket "Workers: $ready_workers ready, $busy_workers busy (total " . scalar(@workers) . ")\n";
                    print $master_socket "Auto-rescan: " . ($auto_rescan ? "enabled" : "disabled") . "\n";

                    # Show pending composite targets (blocking completion)
                    if ($pending_composite_count > 0) {
                        print $master_socket "Pending composite targets:\n";
                        for my $target (sort keys %pending_composite) {
                            my $comp = $pending_composite{$target};
                            my $dep_count = scalar(@{$comp->{deps} || []});
                            print $master_socket "  $target (waiting for $dep_count deps)\n";
                            # Show first few pending deps
                            my @deps = @{$comp->{deps} || []};
                            my $max_show = $#deps < 4 ? $#deps : 4;
                            for my $i (0 .. $max_show) {
                                print $master_socket "    - $deps[$i]\n";
                            }
                            if (@deps > 5) {
                                print $master_socket "    ... and " . (@deps - 5) . " more\n";
                            }
                        }
                    }

                    # Show child relay state
                    if (@child_sockets > 0) {
                        my ($qi, $ri) = build_status_indexes();
                        print $master_socket "Child relays: " . scalar(@child_sockets) . "\n";
                        print_child_relay_status($master_socket, 10, $qi, $ri);
                    }

                    # Show builtin fork state
                    my $bf_count = scalar(keys %builtin_fork_pipes);
                    if ($bf_count > 0) {
                        print $master_socket "Builtin forks: $bf_count\n";
                        for my $key (keys %builtin_fork_pipes) {
                            my $info = $builtin_fork_pipes{$key};
                            print $master_socket "  target=$info->{target}  pid=$info->{pid}\n";
                        }
                    }

                    # Show dispatch layer info
                    print $master_socket "Dispatch layers: current=$current_dispatch_layer max=$max_dispatch_layer\n";
                    for my $li (0 .. $max_dispatch_layer) {
                        my $lr = $job_layers[$li];
                        my $count = $lr ? scalar(@$lr) : 0;
                        next if $count == 0;
                        print $master_socket "  layer $li: $count jobs\n";
                    }

                    print $master_socket "=== End Status ===\n";
                    print $master_socket "STATUS_END\n";
                    $master_socket->flush();

                } elsif ($line =~ /^CLI_OWNER (\d+)$/) {
                    # Update CLI owner in job master
                    my $new_owner = $1;
                    $SmakCli::cli_owner = $new_owner;
                    $ENV{SMAK_CLI_PID} = $new_owner;
                    vprint "CLI ownership claimed by PID $new_owner\n";

                    # Broadcast to all workers via socket
                    for my $worker (@workers) {
                        print $worker "CLI_OWNER $new_owner\n";
                        $worker->flush() if $worker->can('flush');
                    }

                    # Send SIGWINCH to job master itself to trigger any handlers
                    kill 'WINCH', $$;

                } elsif ($line =~ /^BUILD (.+)$/) {
                    # Handle recursive smak invocation - child smak is relaying its build request
                    my $build_args = $1;
                    warn "Received BUILD request: $build_args\n" if $ENV{SMAK_DEBUG};

                    # Parse: makefile directory [VAR=value...] target1 target2 ...
                    my @parts = split(/\s+/, $build_args);
                    my $sub_makefile = shift @parts;
                    my $dir = shift @parts;

                    # Separate variable assignments (contain '=') from targets
                    my @var_assignments;
                    my @targets;
                    for my $part (@parts) {
                        if ($part =~ /^([A-Za-z_][A-Za-z0-9_]*)=(.*)$/) {
                            push @var_assignments, [$1, $2];
                        } else {
                            push @targets, $part;
                        }
                    }

                    # Save current directory
                    use Cwd 'getcwd';
                    my $saved_cwd = getcwd();

                    # Change to target directory
                    chdir($dir) or do {
                        warn "Failed to chdir to $dir: $!\n";
                        print $socket "COMPLETE 1\n";
                        next;
                    };

                    # Save and set command-line variable overrides
                    my %saved_vars;
                    for my $assignment (@var_assignments) {
                        my ($var, $val) = @$assignment;
                        # Decode base64 if needed
                        if ($val =~ /^BASE64:(.+)$/) {
                            require MIME::Base64;
                            $val = MIME::Base64::decode_base64($1);
                        }
                        $saved_vars{$var} = $MV{$var};
                        $MV{$var} = $val;
                        warn "BUILD: Set variable $var\n" if $ENV{SMAK_DEBUG};
                    }

                    # Parse makefile in new directory if needed
                    my $saved_makefile = $makefile;
                    my $new_makefile = $sub_makefile || default_makefile();
                    if (!exists $fixed_deps{"$new_makefile\t" . ($targets[0] || 'all')}) {
                        eval { parse_makefile($new_makefile); };
                        if ($@) {
                            warn "Failed to parse makefile in $dir: $@\n";
                            # Restore variables
                            for my $var (keys %saved_vars) {
                                if (defined $saved_vars{$var}) {
                                    $MV{$var} = $saved_vars{$var};
                                } else {
                                    delete $MV{$var};
                                }
                            }
                            chdir($saved_cwd);
                            $makefile = $saved_makefile;
                            print $socket "COMPLETE 1\n";
                            next;
                        }
                    }
                    $makefile = $new_makefile;

                    # Queue targets for parallel dispatch (instead of sequential build_target)
                    # Use $dir as prefix for directory-qualified target tracking
                    my $prefix = ($dir eq '.' || $dir eq $saved_cwd) ? '' : $dir;
                    for my $target (@targets) {
                        queue_target_recursive($target, $dir, $master_socket, 0, $prefix);
                    }

                    # Restore directory and makefile (targets are now queued)
                    chdir($saved_cwd);
                    $makefile = $saved_makefile;

                    # Track this socket so we can send COMPLETE when all queued work finishes
                    # For now, send COMPLETE immediately - the work is queued and will dispatch
                    # TODO: properly track completion of these specific targets
                    print $socket "COMPLETE 0\n";
                    $socket->flush();

                } elsif ($line =~ /^SUBMIT_JOB$/) {
                    # Read job details (temporarily switch to blocking for multi-line protocol)
                    $socket->blocking(1);
                    my $target = <$socket>; chomp $target if defined $target;
                    my $dir = <$socket>; chomp $dir if defined $dir;
                    my $cmd = <$socket>; chomp $cmd if defined $cmd;
                    $socket->blocking(0);

                    vprint "Received job request for target: $target\n";
                    $jobs_submitted++;
                    print STDERR "DEBUG: Jobs submitted: $jobs_submitted\n" if $ENV{SMAK_DEBUG};

                    # Reset ALL build state for new build
                    # This ensures stale state from previous builds doesn't interfere
                    if (@job_queue == 0 && keys(%running_jobs) == 0) {
                        $current_dispatch_layer = 0;
                        $max_dispatch_layer = 0;
                        @job_layers = ();
                        %completed_targets = ();
                        %in_progress = ();
                        %failed_targets = ();
                        %phony_ran_this_session = ();
                        %stale_targets_cache = ();
                        $jobs_submitted = 1;  # This is the first job of a new build
                        $jobs_completed = 0;
                        $idle_sent = 0;
                        # a failure stopped the last build, not this one
                        $stop_requested = 0;
                        $max_exit_code = 0;
                        $failed_job_count = 0;
                        %pending_composite = ();
                        print STDERR "DEBUG: Reset ALL build state for new build\n" if $ENV{SMAK_DEBUG};
                    }

                    # Lookup dependencies using the key format "makefile\ttarget"
                    my $key = "$makefile\t$target";
                    my @deps;
                    my $rule = '';

                    # Find target in fixed, pattern, or pseudo rules
                    if (exists $fixed_deps{$key}) {
                        @deps = @{$fixed_deps{$key} || []};
                        $rule = $fixed_rule{$key} || '';
                        print STDERR "DEBUG: Found '$target' in fixed_deps\n" if $ENV{SMAK_DEBUG};
                    } elsif (exists $pattern_deps{$key}) {
                        @deps = @{$pattern_deps{$key} || []};
                        $rule = $pattern_rule{$key} || '';
                        print STDERR "DEBUG: Found '$target' in pattern_deps\n" if $ENV{SMAK_DEBUG};
                    } elsif (exists $pseudo_deps{$key}) {
                        @deps = @{$pseudo_deps{$key} || []};
                        $rule = $pseudo_rule{$key} || '';
                        print STDERR "DEBUG: Found '$target' in pseudo_deps\n" if $ENV{SMAK_DEBUG};
                    } else {
                        print STDERR "DEBUG: '$target' NOT found in any dependency tables\n" if $ENV{SMAK_DEBUG};
                    }

                    print STDERR "DEBUG: Target '$target' has " . scalar(@deps) . " dependencies\n" if $ENV{SMAK_DEBUG};
                    print STDERR "DEBUG: Dependencies: " . join(', ', @deps) . "\n" if $ENV{SMAK_DEBUG} && @deps;

                    # Use recursive queuing to handle dependencies
                    # Compute prefix from dir for directory-qualified tracking
                    my $prefix = '';
                    if ($dir && $dir ne '.' && $dir !~ m{^/}) {
                        $prefix = $dir;  # Relative subdirectory becomes the prefix
                    }
                    queue_target_recursive($target, $dir, $master_socket, 0, $prefix);

                    vprint "Job queue now has " . scalar(@job_queue) . " jobs\n";
                    broadcast_observers("QUEUED $target");

                    # Try to dispatch
                    dispatch_jobs();

                    # Reset timeout counter and idle flag after job submission
                    $idle_timeouts = 0;
                    $idle_sent = 0;

                    # Check if target is already complete AND no work was dispatched
                    # If so, send JOB_COMPLETE immediately so client doesn't hang
                    # Only do this if the target is truly done with no pending work

                    # Check if target is phony (should never be cached as complete)
                    my $is_common_phony = $target =~ /^(all|clean|install|test|check|depend|dist|
                                                        distclean|maintainer-clean|mostlyclean|
                                                        cmake_check_build_system|help|list|
                                                        package|preinstall|rebuild_cache|edit_cache)$/x;
                    my $is_phony = $is_common_phony || exists $pseudo_deps{"$makefile\t$target"};

                    my $target_complete = !$is_phony && (exists $completed_targets{$target} ||
                                          (exists $in_progress{$target} && $in_progress{$target} eq "done"));
                    my $target_failed = (exists $failed_targets{$target} ||
                                        (exists $in_progress{$target} && $in_progress{$target} eq "failed"));

                    # Check if target or its dependencies are being built
                    my $work_in_progress = (exists $in_progress{$target} &&
                                           $in_progress{$target} ne "done" &&
                                           $in_progress{$target} ne "failed") ||
                                          (@job_queue > 0) ||
                                          (keys %running_jobs > 0);

                    if ($target_complete && !$work_in_progress) {
                        print $master_socket "JOB_COMPLETE $target 0\n" if $master_socket && defined fileno($master_socket);
                        check_child_completion($target, 0);
                        print STDERR "Target '$target' already up-to-date, notified client\n" if $ENV{SMAK_DEBUG};
                        # Send IDLE since no work is pending
                        if (!$idle_sent && $master_socket) {
                            my $idle_time = Time::HiRes::time();
                            remove_intermediate_jobs($master_socket);   # make deletes them at its end
                            print $master_socket "IDLE 0 $idle_time\n";
                            $master_socket->flush();
                            $idle_sent = 1;
                        }
                    } elsif ($target_failed && !$work_in_progress) {
                        my $exit_code = $failed_targets{$target} || 1;
                        print $master_socket "JOB_COMPLETE $target $exit_code\n" if $master_socket && defined fileno($master_socket);
                        check_child_completion($target, $exit_code);
                        print STDERR "Target '$target' already failed, notified client (exit $exit_code)\n" if $ENV{SMAK_DEBUG};
                        # Send IDLE since no work is pending
                        if (!$idle_sent && $master_socket) {
                            my $idle_time = Time::HiRes::time();
                            remove_intermediate_jobs($master_socket);   # make deletes them at its end
                            print $master_socket "IDLE $exit_code $idle_time\n";
                            $master_socket->flush();
                            $idle_sent = 1;
                        }
                    }
                    # Otherwise, work is in progress - JOB_COMPLETE will be sent when work finishes

                } elsif ($line =~ /^COMMAND\s+(.*)/) {
		    print STDERR "Command: $1\n";
		    interactive_debug($master_socket,$1);
		    print $master_socket "END_COMMAND\n";
		    
                } elsif ($line =~ /^IN_PROGRESS(\s(.*))*$/) {
		    my $op = $2;
		    my $clear = ($op =~ /clear/i);
		    foreach my $target (keys %in_progress)  {
			my $status = $in_progress{$target};
			my $message = $status;
			if (! defined $message) {
			    $message = "unknown";
			}
			# If it's a socket reference, query the worker for actual status
			if (ref($status) eq 'IO::Socket::INET') {
			    eval {
				local $SIG{ALRM} = sub { die "timeout\n" };
				alarm(1);  # 1 second timeout
				print $status "STATUS\n";
				$message = <$status>;
				alarm(0);
				if (defined $message) {
				    chomp $message;
				    # Response format: "RUNNING task_id" or "READY"
				    if ("" eq $message) {
					$message = "with worker(?)";
				    }
				}
			    };
			    if ($@) {
				$message = "worker unresponsive";
			    }
			}

			# When clearing, skip printing 'done' entries and remove them
			if ('done' eq $status && $clear) {
			    delete $in_progress{$target};
			    next;  # Skip printing this entry
			}

			print $master_socket "$target\t$message\n";
		    }
		    print $master_socket "PROGRESS_END\n";

                } elsif ($line =~ /^STATUS$/) {
                    # Send status information
                    send_status($master_socket);

                } elsif ($line =~ /^LIST_TASKS$/) {
                    # Send task list to master
                    print $master_socket "Queued tasks: " . scalar(@job_queue) . "\n";
                    for my $job (@job_queue) {
                        print $master_socket "  [QUEUED] $job->{target}\n";
                    }
                    print $master_socket "Running tasks: " . scalar(keys %running_jobs) . "\n";
                    for my $task_id (sort { $a <=> $b } keys %running_jobs) {
                        my $job = $running_jobs{$task_id};
                        my $state = $job->{started} ? 'RUNNING' : 'DISPATCHED';
                        print $master_socket "  [$state] Task $task_id: $job->{target}\n";
                    }
                    print $master_socket "TASKS_END\n";

                } elsif ($line =~ /^KILL_WORKERS$/) {
                    # Cancel all running jobs but keep workers alive
                    print STDERR "Cancelling all running jobs\n";
                    my $cancelled_count = 0;
                    for my $worker (@workers) {
                        if (!$worker_status{$worker}{ready}) {
                            # Worker is busy - send cancel
                            print $worker "CANCEL\n";
                            $cancelled_count++;
                        }
                    }
                    # Clear all build state so next build can start fresh
                    my $queue_cleared = scalar(@job_queue);
                    @job_queue = ();
                    %running_jobs = ();
                    %in_progress = ();
                    print $master_socket "Cancelled $cancelled_count job(s), cleared $queue_cleared queued\n";

                } elsif ($line =~ /^SHUTDOWN$/) {
                    # Shutdown the job server completely
                    print STDERR "Job server shutting down\n";
                    # Send SHUTDOWN to all workers
                    for my $worker (@workers) {
                        print $worker "SHUTDOWN\n";
                    }
                    # Close all connections
                    for my $worker (@workers) {
                        close($worker);
                    }
                    print $master_socket "OK\n";
                    close($master_socket);
                    remove_connect_files();
                    exit(0);

                } elsif ($line =~ /^BENCHMARK$/) {
                    # Benchmark worker communication latency
                    use Time::HiRes qw(time);

                    print $master_socket "Benchmarking worker communication...\n";
                    my $num_tests = 100;
                    my $total_time = 0;

                    # Find a ready worker
                    my $test_worker;
                    for my $w (@workers) {
                        if ($worker_status{$w}{ready}) {
                            $test_worker = $w;
                            last;
                        }
                    }

                    if (!$test_worker) {
                        print $master_socket "ERROR: No ready workers available\n";
                    } else {
                        # Send test tasks
                        for my $i (1..$num_tests) {
                            my $start = time();

                            # Send dummy task using EXTERNAL_CMDS protocol
                            print $test_worker "TASK $i\n";
                            print $test_worker "DIR /tmp\n";
                            print $test_worker "EXTERNAL_CMDS 1\n";
                            print $test_worker "true\n";
                            print $test_worker "TRAILING_BUILTINS 0\n";

                            # Read responses until READY
                            while (1) {
                                my $resp = <$test_worker>;
                                last unless defined $resp;
                                chomp $resp;
                                last if $resp eq 'READY';
                            }

                            $total_time += (time() - $start);
                        }

                        my $avg_ms = ($total_time / $num_tests) * 1000;
                        my $throughput = $num_tests / $total_time;

                        print $master_socket sprintf("Completed %d round-trips in %.3fs\n", $num_tests, $total_time);
                        print $master_socket sprintf("Average latency: %.2f ms/command\n", $avg_ms);
                        print $master_socket sprintf("Throughput: %.1f commands/sec\n", $throughput);
                    }

                } elsif ($line =~ /^ADD_WORKER (\d+)$/) {
                    my $count = $1;
                    print STDERR "Adding $count worker(s)\n";

                    my $worker_port = $worker_server->sockport();
                    for (my $i = 0; $i < $count; $i++) {
                        my $worker_pid = fork();
                        if ($worker_pid == 0) {
                            if (@ssh_hosts) {
                                spawn_ssh_worker($ssh_hosts[0]{host}, $worker_port, $ssh_hosts[0]{mount});
                            } elsif ($ssh_host) {
                                spawn_ssh_worker($ssh_host, $worker_port, undef);
                            } else {
                                exec($worker_script, "127.0.0.1:$worker_port");
                                die "Failed to exec worker: $!\n";
                            }
                        }
                    }
		    my $w = 1 + $#workers;
                    print $master_socket "Added $count worker(s), total is $w. Workers will connect asynchronously.\n";

                } elsif ($line =~ /^REMOVE_WORKER (\d+)$/) {
                    my $count = $1;
                    my $removed = 0;

                    # Remove idle workers (ready workers first, to avoid interrupting running jobs)
                    for my $worker (@workers) {
                        last if $removed >= $count;
                        if ($worker_status{$worker}{ready}) {
                            print STDERR "Removing ready worker\n";
                            print $worker "SHUTDOWN\n";
                            close($worker);
                            $select->remove($worker);
                            delete $worker_status{$worker};
                            $removed++;
                        }
                    }

                    # Update workers array
                    @workers = grep { exists $worker_status{$_} } @workers;
		    my $w_count = 1 + $#workers;

                    if ($removed < $count) {
                        print $master_socket "Removed $removed, now have $w_count worker(s) (only $removed idle workers available)\n";
                    } else {
                        print $master_socket "Removed $count worker(s), $w_count remain\n";
                    }

                } elsif ($line =~ /^RESTART_WORKERS (\d+)$/) {
                    my $new_count = $1;
                    print STDERR "Restarting workers ($new_count)\n";
                    for my $worker (@workers) {
                        print $worker "SHUTDOWN\n";
                        close($worker);
                        $select->remove($worker);
                    }
                    @workers = ();
                    %worker_status = ();
                    %running_jobs = ();

                    my $worker_port = $worker_server->sockport();
                    for (my $i = 0; $i < $new_count; $i++) {
                        my $worker_pid = fork();
                        if ($worker_pid == 0) {
                            if (@ssh_hosts) {
                                my $rh = $ssh_hosts[$i % scalar(@ssh_hosts)];
                                spawn_ssh_worker($rh->{host}, $worker_port, $rh->{mount});
                            } elsif ($ssh_host) {
                                spawn_ssh_worker($ssh_host, $worker_port, undef);
                            } else {
                                exec($worker_script, "127.0.0.1:$worker_port");
                                die "Failed to exec worker: $!\n";
                            }
                        }
                    }
                    print $master_socket "Restarting $new_count workers...\n";

                } elsif ($line =~ /^RESET$/) {
                    # Clear build state to allow rebuilding after clean
                    print STDERR "Resetting build state...\n";
                    %completed_targets = ();
                    %failed_targets = ();
                    %in_progress = ();
                    %pending_composite = ();
                    %retry_counts = ();
                    @job_queue = ();
                    %stale_targets_cache = ();
                    $stop_requested = 0;
                    $max_exit_code = 0;
                    $failed_job_count = 0;
                    print STDERR "Build state cleared: all targets will be re-evaluated\n";
                    print $master_socket "Build state reset. All targets will be re-evaluated on next build.\n";

                } elsif ($line =~ /^RESCAN(_AUTO|_NOAUTO)?$/) {
                    # Rescan timestamps and mark stale targets
                    my $mode = $1 || '';
                    my $auto = ($mode eq '_AUTO');
                    my $noauto = ($mode eq '_NOAUTO');
                    my $stale_count = 0;

                    if ($noauto) {
                        # Disable auto-rescan
                        $auto_rescan = 0;
                        print $master_socket "Auto-rescan disabled.\n";
                    } else {
                        print STDERR "Rescanning file timestamps...\n" if $ENV{SMAK_DEBUG};

                        # Get makefile directory for relative path resolution
                        my $makefile_dir = $makefile;
                        $makefile_dir =~ s{/[^/]*$}{};  # Remove filename
                        $makefile_dir = '.' if $makefile_dir eq $makefile;  # No dir separator found

                        # Check all completed targets to see if they need rebuilding
                        for my $target (keys %completed_targets) {
                            # Get full path to target
                            my $target_path = $target =~ m{^/} ? $target : "$makefile_dir/$target";

                            # If target was deleted, mark as stale
                            if (!-e $target_path) {
                                delete $completed_targets{$target};
                                delete $in_progress{$target};
                                $stale_targets_cache{$target} = time();
                                $stale_count++;
                                print STDERR "  Marked stale (deleted): $target\n" if $ENV{SMAK_DEBUG};
                                next;
                            }

                            # Check if existing target needs rebuilding based on dependencies
                            if (needs_rebuild($target)) {
                                delete $completed_targets{$target};
                                delete $in_progress{$target};  # Also clear from in_progress
                                $stale_targets_cache{$target} = time();
                                $stale_count++;
                                print STDERR "  Marked stale (modified): $target\n" if $ENV{SMAK_DEBUG};
                            }
                        }

                        # Also check failed targets - if their dependencies are now stale, clear the failed status
                        for my $target (keys %failed_targets) {
                            if (needs_rebuild($target)) {
                                delete $failed_targets{$target};
                                delete $in_progress{$target};
                                $stale_targets_cache{$target} = time();
                                $stale_count++;
                                print STDERR "  Cleared failed status (dependencies changed): $target\n" if $ENV{SMAK_DEBUG};
                            }
                        }

                        # Clear failed composite targets if any of their dependencies became stale
                        for my $target (keys %in_progress) {
                            if ($in_progress{$target} eq 'failed') {
                                # Check if this is a composite target (has dependencies)
                                my $target_key = "$makefile\t$target";
                                if (exists $fixed_deps{$target_key} || exists $pattern_deps{$target_key}) {
                                    my @deps = exists $fixed_deps{$target_key} ? @{$fixed_deps{$target_key}} :
                                               exists $pattern_deps{$target_key} ? @{$pattern_deps{$target_key}} : ();

                                    # Check if any dependency is now stale
                                    my $has_stale_dep = 0;
                                    for my $dep (@deps) {
                                        if (exists $stale_targets_cache{$dep} ||
                                            (!exists $completed_targets{$dep} && !exists $phony_ran_this_session{$dep} && !exists $failed_targets{$dep})) {
                                            $has_stale_dep = 1;
                                            last;
                                        }
                                    }

                                    if ($has_stale_dep) {
                                        delete $in_progress{$target};
                                        delete $failed_targets{$target};
                                        print STDERR "  Cleared failed composite target (dependencies changed): $target\n" if $ENV{SMAK_DEBUG};
                                        $stale_count++;
                                    }
                                }
                            }
                        }

                        if ($auto) {
                            # Check if FUSE watch mode is active
                            if ($fuse_auto_clear) {
                                print $master_socket "rescan -auto can't be activated unless you do 'unwatch' first.\n";
                            } else {
                                # Enable periodic rescanning in check_queue_state
                                $auto_rescan = 1;
                                print $master_socket "Auto-rescan enabled. Found $stale_count stale target(s).\n";
                            }
                        } else {
                            print $master_socket "Rescan complete. Marked $stale_count target(s) as stale.\n";
                        }
                    }

                } elsif ($line =~ /^LIST_FILES$/) {
                    # List tracked file modifications
                    if ($fuse_socket) {
                        print $master_socket "Tracked file modifications:\n";
                        for my $path (sort keys %file_modifications) {
                            my $info = $file_modifications{$path};
                            my $pids = join(', ', @{$info->{workers}});
                            print $master_socket "  $path (PIDs: $pids)\n";
                        }
                        print $master_socket "FILES_END\n";
                    } else {
                        print $master_socket "FUSE monitoring not available\n";
                        print $master_socket "FILES_END\n";
                    }

                } elsif ($line =~ /^MARK_DIRTY:(.+)$/) {
                    # Mark a file as dirty (out-of-date)
                    my $file = $1;
                    $dirty_files{$file} = 1;

                    # Clear from completed targets and in_progress so it will be rebuilt
                    # This handles both direct removal (rm command) and FUSE events
                    delete $completed_targets{$file};
                    delete $in_progress{$file};

                    # Also try with absolute path in case it was tracked that way
                    my $abs_path = File::Spec->rel2abs($file);
                    delete $completed_targets{$abs_path};
                    delete $in_progress{$abs_path};

                    print STDERR "Marked file as dirty: $file\n" if $ENV{SMAK_DEBUG};

                } elsif ($line =~ /^BUILD:(.+)$/) {
                    # Build a target in the job server context (has access to dirty_files)
                    my $target = $1;
                    eval {
                        build_target($target);
                    };
                    if ($@) {
                        my $error = $@;
                        chomp $error;
                        print $master_socket "BUILD_ERROR:$error\n";
                    } else {
                        print $master_socket "BUILD_SUCCESS\n";
                    }
                    print $master_socket "BUILD_END\n";

                } elsif ($line =~ /^LIST_STALE$/) {
                    # List targets that need rebuilding based on tracked modifications and dirty files
                    eval {
                        my %stale_targets;

                        # First, include targets from the stale cache (populated during initial pass/dry-run)
                        for my $target (keys %stale_targets_cache) {
                            $stale_targets{$target} = 1;
                        }

                        # Get current working directory to create relative paths
                        my $cwd = abs_path('.');

                        # Combine FUSE-tracked modifications and manually marked dirty files
                        my @all_modified_files = (keys %file_modifications, keys %dirty_files);

                        # For each modified file, find targets that depend on it
                        for my $modified_file (@all_modified_files) {
                        # Try multiple path variations for matching
                        my @path_variations;

                        # Original path
                        push @path_variations, $modified_file;

                        # Just filename
                        my $basename = $modified_file;
                        $basename =~ s{^.*/}{};
                        push @path_variations, $basename;

                        # Relative to CWD
                        if ($modified_file =~ /^\Q$cwd\E\/(.+)$/) {
                            push @path_variations, $1;
                        }

                        # Check all dependency hashes for this file
                        for my $key (keys %fixed_deps) {
                            my $deps_ref = $fixed_deps{$key};
                            next unless defined $deps_ref && ref($deps_ref) eq 'ARRAY';

                            # Extract target name from key (format: "makefile\ttarget")
                            my ($mf, $target) = split(/\t/, $key, 2);

                            # Check each dependency
                            my @deps = @$deps_ref;
                            for my $dep (@deps) {
                                for my $path_var (@path_variations) {
                                    if ($dep eq $path_var || $dep =~ /\Q$path_var\E$/) {
                                        $stale_targets{$target} = 1;
                                        last;
                                    }
                                }
                            }
                        }

                        # Also check pattern deps
                        for my $pattern_key (keys %pattern_deps) {
                            my $deps_ref = $pattern_deps{$pattern_key};
                            next unless defined $deps_ref && ref($deps_ref) eq 'ARRAY';

                            # Extract pattern from key (format: "makefile\tpattern")
                            my ($mf, $pattern) = split(/\t/, $pattern_key, 2);

                            my @deps = @$deps_ref;
                            for my $dep (@deps) {
                                for my $path_var (@path_variations) {
                                    if ($dep eq $path_var || $dep =~ /\Q$path_var\E$/) {
                                        # Find targets matching this pattern
                                        for my $target_key (keys %fixed_deps) {
                                            my ($target_mf, $target) = split(/\t/, $target_key, 2);
                                            if ($target =~ /$pattern/) {
                                                $stale_targets{$target} = 1;
                                            }
                                        }
                                        last;
                                    }
                                }
                            }
                        }
                    }

                    # Check for .d dependency files
                    # .d files are generated by compiler (e.g., gcc -MMD) and contain
                    # explicit target: dependency mappings
                    for my $modified_file (@all_modified_files) {
                        # For source files, look for corresponding .d files
                        # Pattern: foo.C -> foo.C.o.d or foo.o.d
                        next unless $modified_file =~ /\.(c|cc|cpp|C|cxx|c\+\+)$/;

                        my $basename = $modified_file;
                        $basename =~ s{^.*/}{};  # Remove directory path

                        # Generate potential .d file names
                        my @potential_d_files;

                        # Try: foo.C.o.d (source.ext.o.d pattern)
                        push @potential_d_files, `find . -name '$basename.o.d' 2>/dev/null`;

                        # Try: foo.o.d (base.o.d pattern)
                        if ($basename =~ /^(.+)\.(c|cc|cpp|C|cxx|c\+\+)$/) {
                            my $base = $1;
                            push @potential_d_files, `find . -name '$base.o.d' 2>/dev/null`;
                        }

                        chomp @potential_d_files;

                        for my $d_file (@potential_d_files) {
                            next unless -f $d_file;

                            # Parse the .d file to extract target
                            open(my $fh, '<', $d_file) or next;
                            my $content = do { local $/; <$fh> };
                            close($fh);

                            # .d file format: target: dep1 dep2 \
                            #                  dep3 dep4
                            if ($content =~ /^([^:]+):/) {
                                my $target = $1;
                                $target =~ s/^\s+|\s+$//g;
                                $stale_targets{$target} = 1;
                                print STDERR "Found stale target via .d file: $target (depends on $modified_file)\n" if $ENV{SMAK_DEBUG};
                            }
                        }
                    }

                    # Send stale targets
                    for my $target (sort keys %stale_targets) {
                        print $master_socket "STALE:$target\n";
                    }
                    };  # Close eval block

                    if ($@) {
                        print STDERR "Error in LIST_STALE: $@\n" if $ENV{SMAK_DEBUG};
                    }

                    # Always send end marker, even if there was an error
                    print $master_socket "STALE_END\n";

                } elsif ($line =~ /^NEEDS:(.+)$/) {
                    # Show which targets depend on a specific file
                    # Wrap in eval to catch any errors
                    eval {
                        my $query_file = $1;
                        my %matching_targets;

                        warn "DEBUG: NEEDS query for '$query_file'\n" if $ENV{SMAK_DEBUG};

                        # Get current working directory for relative path handling
                        my $cwd = abs_path('.') || '.';

                        # Generate path variations for the query file
                        my @path_variations;
                        push @path_variations, $query_file;

                        # Add absolute path if query is relative
                        if ($query_file !~ /^\//) {
                            push @path_variations, "$cwd/$query_file";
                        }

                        # Add just basename
                        my $basename = $query_file;
                        $basename =~ s{^.*/}{};
                        push @path_variations, $basename unless $basename eq $query_file;

                        # Check all dependency hashes
                        if (%fixed_deps) {
                            for my $target (keys %fixed_deps) {
                                my $deps_ref = $fixed_deps{$target};
                                next unless defined $deps_ref;

                                # fixed_deps stores arrayrefs, not strings
                                my @deps = ref($deps_ref) eq 'ARRAY' ? @$deps_ref : ();
                                @deps = map {
                                    my $dep = $_;
                                    # Expand $MV{VAR} references
                                    while ($dep =~ /\$MV\{([^}]+)\}/) {
                                        my $var = $1;
                                        my $val = $MV{$var} // '';
                                        $dep =~ s/\$MV\{\Q$var\E\}/$val/;
                                    }
                                    # If expansion resulted in multiple space-separated values, split them
                                    if ($dep =~ /\s/) {
                                        split /\s+/, $dep;
                                    } else {
                                        $dep;
                                    }
                                } @deps;
                                # Flatten and filter empty strings
                                @deps = grep { $_ ne '' } @deps;

                                # Check each dependency
                                for my $dep (@deps) {
                                    for my $path_var (@path_variations) {
                                        if ($dep eq $path_var || $dep =~ /\Q$path_var\E$/) {
                                            $matching_targets{$target} = 1;
                                            last;
                                        }
                                    }
                                }
                            }
                        }

                        # Also check pattern deps
                        if (%pattern_deps) {
                            for my $pattern (keys %pattern_deps) {
                                my $deps_ref = $pattern_deps{$pattern};
                                next unless defined $deps_ref;

                                # pattern_deps stores arrayrefs, not strings
                                my @deps = ref($deps_ref) eq 'ARRAY' ? @$deps_ref : ();
                                @deps = map {
                                    my $dep = $_;
                                    # Expand $MV{VAR} references
                                    while ($dep =~ /\$MV\{([^}]+)\}/) {
                                        my $var = $1;
                                        my $val = $MV{$var} // '';
                                        $dep =~ s/\$MV\{\Q$var\E\}/$val/;
                                    }
                                    # If expansion resulted in multiple space-separated values, split them
                                    if ($dep =~ /\s/) {
                                        split /\s+/, $dep;
                                    } else {
                                        $dep;
                                    }
                                } @deps;
                                # Flatten and filter empty strings
                                @deps = grep { $_ ne '' } @deps;

                                # Check each dependency
                                for my $dep (@deps) {
                                    for my $path_var (@path_variations) {
                                        if ($dep eq $path_var || $dep =~ /\Q$path_var\E$/) {
                                            # Find targets matching this pattern
                                            for my $target (keys %fixed_deps) {
                                                if ($target =~ /$pattern/) {
                                                    $matching_targets{$target} = 1;
                                                }
                                            }
                                            last;
                                        }
                                    }
                                }
                            }
                        }

                        # Send matching targets (strip makefile prefix from keys)
                        for my $key (sort keys %matching_targets) {
                            # Extract just the target name from "makefile\ttarget" format
                            my ($mf, $target) = split(/\t/, $key, 2);
                            $target = $key unless defined $target;  # Fallback if no tab
                            print $master_socket "NEEDS:$target\n";
                        }
                    };
                    if ($@) {
                        print STDERR "Error processing NEEDS request: $@\n" if $ENV{SMAK_DEBUG};
                    }
                    # Always send end marker even if there was an error
                    print $master_socket "NEEDS_END\n";
                    $master_socket->flush();

                } elsif ($line =~ /^WATCH_START$/) {
                    # Enable watch mode - send file change notifications to this client
                    if ($fuse_socket) {
                        $watch_client = $master_socket;
                        $fuse_auto_clear = 1;  # Enable auto-clear (like rescan -auto)
                        print $master_socket "WATCH_STARTED\n";
                        print STDERR "Watch mode enabled (FUSE auto-clear active)\n" if $ENV{SMAK_DEBUG};
                    } else {
                        print $master_socket "WATCH_UNAVAILABLE (no FUSE)\n";
                    }

                } elsif ($line =~ /^WATCH_STOP$/) {
                    # Disable watch mode
                    if ($watch_client && $watch_client == $master_socket) {
                        $watch_client = undef;
                        $fuse_auto_clear = 0;  # Disable auto-clear, events still collected
                        print $master_socket "WATCH_STOPPED\n";
                        print STDERR "Watch mode disabled (FUSE events saved for manual rescan)\n" if $ENV{SMAK_DEBUG};
                    } else {
                        print $master_socket "WATCH_NOT_ACTIVE\n";
                    }

                } elsif ($line =~ /^ENV (\w+)=(.*)$/) {
                    # Update environment variable in job-master and workers
                    my ($var, $value) = ($1, $2);
                    $ENV{$var} = $value;
                    $worker_env{$var} = $value;

                    # Send update to all connected workers
                    for my $worker (@workers) {
                        print $worker "ENV_START\n";
                        print $worker "ENV $var=$value\n";
                        print $worker "ENV_END\n";
                    }

                    print STDERR "Updated environment: $var=$value\n" if $ENV{SMAK_DEBUG};
                }

                } # end while(1) MASTER_READ loop
                $socket->blocking(1);

            } elsif (grep { $_ == $socket } @child_sockets) {
                # Message from a child smak - drain ALL available messages
                # (Perl's <> reads kernel buffer into userspace; select() only sees kernel buffer,
                # so we must loop to consume all buffered data or messages get stranded)
                $socket->blocking(0);

              CHILD_READ:
                while (1) {
                my $line = <$socket>;
                unless (defined $line) {
                    if ($!{EAGAIN} || $!{EWOULDBLOCK}) {
                        # No more data right now - break to continue with select loop
                        last CHILD_READ;
                    }
                    # Child disconnected - clean up tracking
                    print STDERR "Child smak disconnected\n" if $ENV{SMAK_DEBUG};
                    if (exists $child_job_targets{$socket}) {
                        for my $t (keys %{$child_job_targets{$socket}}) {
                            delete $target_to_child{$t};
                        }
                        delete $child_job_targets{$socket};
                    }
                    delete $child_exit_codes{$socket};
                    delete $child_all_submitted{$socket};
                    delete $child_env{$socket};
                    delete $child_next_job_env{$socket};
                    $select->remove($socket);
                    @child_sockets = grep { $_ != $socket } @child_sockets;
                    close($socket);
                    last CHILD_READ;
                }
                chomp $line;

                if ($line =~ /^CHILD_ENV (\w+)(?:=(.*))?$/) {
                    # A variable of the environment this child's jobs run in
                    # (no value: not set there)
                    $child_env{$socket}{$1} = $2;
                } elsif ($line =~ /^CHILD_LAST_OUTPUT (.*)$/) {
                    $child_last_output{$socket} = $1;
                } elsif ($line =~ /^CHILD_OUTPUT (.*)$/) {
                    # the sub-make's own lines ("Entering directory")
                    if ($master_socket) { print $master_socket "OUTPUT $1\n"; $master_socket->flush(); }
                    else { print "$1\n"; STDOUT->flush(); }
                } elsif ($line =~ /^CHILD_JOB_ENV (\w+)(?:=(.*))?$/) {
                    # a variable of the environment of the job submitted
                    # next, where its target changes it (no value: not set)
                    $child_next_job_env{$socket}{$1} = $2;
                } elsif ($line eq 'SUBMIT_JOB') {
                    # Child is submitting a job (protocol: target, exec_dir, DEPS N, deps, SIBLINGS N, siblings, COMMAND_LINES N, cmds)
                    # Temporarily switch to blocking for multi-line protocol read
                    $socket->blocking(1);
                    my $target = <$socket>;
                    my $exec_dir = <$socket>;
                    chomp $target if defined $target;
                    chomp $exec_dir if defined $exec_dir;

                    # Read dependency lines
                    my @deps;
                    my $deps_header = <$socket>;
                    chomp $deps_header if defined $deps_header;
                    if (defined $deps_header && $deps_header =~ /^DEPS (\d+)$/) {
                        my $count = $1;
                        for (1..$count) {
                            my $dep_line = <$socket>;
                            chomp $dep_line if defined $dep_line;
                            push @deps, $dep_line if defined $dep_line;
                        }
                    }

                    # Read sibling lines (other targets produced by this same command)
                    my @siblings;
                    my $sib_header = <$socket>;
                    chomp $sib_header if defined $sib_header;
                    if (defined $sib_header && $sib_header =~ /^SIBLINGS (\d+)$/) {
                        my $count = $1;
                        for (1..$count) {
                            my $sib_line = <$socket>;
                            chomp $sib_line if defined $sib_line;
                            push @siblings, $sib_line if defined $sib_line;
                        }
                    }

                    # Read command lines (may follow SIBLINGS or DEPS if no SIBLINGS)
                    my $cmd_header = defined $sib_header && $sib_header =~ /^SIBLINGS/ ? <$socket> : $sib_header;
                    chomp $cmd_header if defined $cmd_header;
                    my ($child_phony, $child_intermediate, $child_always) = (0, 0, 0);
                    my @order_only;
                    # the CHILD_JOB_ENV lines sent before this job
                    my $own_env = delete $child_next_job_env{$socket};
                    while (defined $cmd_header && $cmd_header =~ /^(PHONY|INTERMEDIATE|ALWAYS|ORDER_ONLY (.+))$/) {
                        push @order_only, $2 if defined $2;
                        $child_phony = 1 if $1 eq 'PHONY';
                        $child_always = 1 if $1 eq 'ALWAYS';
                        $child_intermediate = 1 if $1 eq 'INTERMEDIATE';
                        $cmd_header = <$socket>;
                        chomp $cmd_header if defined $cmd_header;
                    }
                    my $command = '';
                    if (defined $cmd_header && $cmd_header =~ /^COMMAND_LINES (\d+)$/) {
                        my $count = $1;
                        my @lines;
                        for (1..$count) {
                            my $cmd_line = <$socket>;
                            chomp $cmd_line if defined $cmd_line;
                            push @lines, $cmd_line if defined $cmd_line;
                        }
                        $command = join("\n", @lines);
                    } else {
                        # Fallback: single-line command (backward compat)
                        $command = $cmd_header // '';
                    }
                    $socket->blocking(0);

                    if (defined $target && defined $exec_dir && $command ne '') {
                        print STDERR "Child submitted job: $target (exec_dir=$exec_dir, deps=" . scalar(@deps) . ", siblings=" . scalar(@siblings) . ")\n" if $ENV{SMAK_DEBUG};

                        # Assert child relay sent fully-expanded commands
                        assert_no_unexpanded_vars($command, $target, 'child-submit');

                        # Qualify target and deps with exec_dir to make them
                        # globally unique — multiple child relays from different
                        # directories may submit targets with the same bare name
                        # (e.g., main.o in both vvp/ and vhdlpp/).
                        if ($exec_dir ne '.' && $exec_dir ne '' && $target !~ m{^/}) {
                            $target = "$exec_dir/$target";
                        }
                        @deps = map { ($_ !~ m{^/} && $exec_dir ne '.' && $exec_dir ne '')
                                      ? "$exec_dir/$_" : $_ } @deps;
                        @siblings = map { ($_ !~ m{^/} && $exec_dir ne '.' && $exec_dir ne '')
                                      ? "$exec_dir/$_" : $_ } @siblings;
                        @order_only = map { ($_ !~ m{^/} && $exec_dir ne '.' && $exec_dir ne '')
                                      ? "$exec_dir/$_" : $_ } @order_only;

                        # Each sub-make runs its goals anew (make would): a target
                        # completed earlier for another relay (redis runs
                        # `make distclean` in deps/ twice) is decided again
                        # (post-processing checks times), not taken as done --
                        # its job was dropped and this relay never completed.
                        delete $completed_targets{$target};
                        delete $failed_targets{$target};
                        delete $in_progress{$target}
                            if ($in_progress{$target} // '') =~ /^(done|failed)$/;

                        # `libzstd.a: ; $(MAKE) $@ BUILD_DIR=..` (zstd): the
                        # sub-make submits the very target whose job is running
                        # it, which then never runs and the outer job never
                        # ends. Give the inner job a path-equivalent name.
                        our %child_target_alias;
                        my $alias = $child_target_alias{$socket} //= {};
                        if (grep { ($running_jobs{$_}{target} // '') eq $target
                                   && runs_sub_make($running_jobs{$_}{command}) } keys %running_jobs) {
                            my $orig = $target;
                            (my $inner = $target) =~ s{([^/]+)$}{./$1};
                            print STDERR "Child job '$orig' is the target of the running sub-make; queued as '$inner'\n" if $ENV{SMAK_DEBUG};
                            $alias->{$orig} = $inner;
                            $target = $inner;
                            # Jobs this relay already queued may depend on it
                            for my $qj (@job_queue) {
                                next unless $qj->{from_child} && ($target_to_child{$qj->{target}} // 0) == $socket;
                                for my $d (@{$qj->{deps} || []}, @{$qj->{order_only_deps} || []}) {
                                    $d = $inner if $d eq $orig;
                                }
                            }
                        }
                        @deps = map { $alias->{$_} // $_ } @deps;
                        @order_only = map { $alias->{$_} // $_ } @order_only;

                        # Track this job belongs to this child socket
                        $child_job_targets{$socket}{$target} = 1;
                        $target_to_child{$target} = $socket;

                        # Also track sibling targets — when this job completes,
                        # all siblings are produced (e.g., bison generates both parse.cc and parse.h)
                        if (@siblings) {
                            $child_target_siblings{$target} = [@siblings];
                            for my $sib (@siblings) {
                                $child_job_targets{$socket}{$sib} = 1;
                                $target_to_child{$sib} = $socket;
                                # Mark siblings as already in progress so they won't be dispatched separately
                                $in_progress{$sib} = "sibling:$target";
                                print STDERR "Child sibling '$sib' will be produced by '$target'\n" if $ENV{SMAK_DEBUG};
                            }
                        }

                        # Queue job with deps (layers computed after all jobs received)
                        push @job_queue, {
                            target => $target,
                            dir => $exec_dir,
                            exec_dir => $exec_dir,
                            command => $command,
                            deps => \@deps,
                            order_only_deps => \@order_only,
                            siblings => \@siblings,
                            layer => 0,
                            from_child => 1,
                            phony => $child_phony,
                            always => $child_always,
                            # the sub-make's environment, then the target's own
                            env => ($own_env ? { %{child_job_env($socket) || {}}, %$own_env }
                                             : child_job_env($socket)),
                        };
                        $relayed_phony{$target} = 1 if $child_phony;
                        if ($child_intermediate) {
                            (my $shown = $target) =~ s{^\Q$exec_dir\E/}{};
                            $intermediate_jobs{$target} = [($target =~ m{^/} ? $target : "$exec_dir/$target"), $shown, $exec_dir];
                        }
                    }
                } elsif ($line =~ /^CHILD_DONE\s*(\d+)?$/) {
                    # Child smak finished submitting all jobs
                    my $job_count = $1 // 0;
                    print STDERR "Child smak done, submitted $job_count jobs\n" if $ENV{SMAK_DEBUG};

                    if ($stop_requested) {
                        # The build stopped on a failure before this sub-make
                        # had sent its jobs (fail_all_child_relays told the
                        # relays there were then; this one came after).  None
                        # of its jobs will run: dispatch_jobs does nothing
                        # once stopped.  It has to be told, or it waits for
                        # ever, and with it the smak that started it and this
                        # job-master, which does not finish while a sub-make
                        # is out.
                        my $code = $max_exit_code || 1;
                        my %gone = map { $_ => 1 } keys %{$child_job_targets{$socket} || {}};
                        @job_queue = grep { !($_->{from_child} && $gone{$_->{target}}) } @job_queue;
                        for my $t (keys %gone) {
                            delete $target_to_child{$t};
                            delete $child_target_siblings{$t};
                        }
                        print STDERR "Build has stopped: CHILD_COMPLETE $code to a sub-make that came after\n" if $ENV{SMAK_DEBUG};
                        print $socket "CHILD_COMPLETE $code\n";
                        $socket->flush();
                        $select->remove($socket);
                        @child_sockets = grep { $_ != $socket } @child_sockets;
                        delete $child_job_targets{$socket};
                        delete $child_exit_codes{$socket};
                        delete $child_all_submitted{$socket};
                        delete $child_env{$socket};
                        close($socket);
                        last CHILD_READ;
                    }

                    # Mark that this child has finished submitting - check_child_completion
                    # can now safely send CHILD_COMPLETE when all jobs are done
                    $child_all_submitted{$socket} = 1;

                    # If child submitted 0 jobs (or all already completed), send CHILD_COMPLETE now
                    if ($job_count == 0 || !exists $child_job_targets{$socket} ||
                        !keys %{$child_job_targets{$socket}}) {
                        my $child_exit = $child_exit_codes{$socket} || 0;
                        print STDERR "Child has no pending jobs, sending CHILD_COMPLETE $child_exit\n" if $ENV{SMAK_DEBUG};
                        print $socket "CHILD_COMPLETE $child_exit\n";
                        $socket->flush();
                        $select->remove($socket);
                        @child_sockets = grep { $_ != $socket } @child_sockets;
                        delete $child_job_targets{$socket};
                        delete $child_exit_codes{$socket};
                        delete $child_all_submitted{$socket};
                        close($socket);
                        last CHILD_READ;
                    }
                    # Otherwise keep socket open - CHILD_COMPLETE sent when all jobs finish
                }
                } # end while(1) CHILD_READ loop
                $socket->blocking(1) if grep { $_ == $socket } @child_sockets;

                # Post-process child jobs: compute layers and check needs_rebuild.
                # Only once a relay has sent all its jobs (CHILD_DONE): deciding
                # "up to date" on part of them skipped jq's relink when
                # builtin.lo was dispatched before libjq.la arrived.
                my @child_jobs = grep { $_->{from_child} && !$_->{child_ready} && $_->{layer} == 0
                                        && $child_all_submitted{$target_to_child{$_->{target}} // ''} } @job_queue;
                $_->{child_ready} = 1 for @child_jobs;
                if (@child_jobs) {
                    # Build set of child job targets for dep classification
                    my %child_targets;
                    for my $job (@child_jobs) {
                        $child_targets{$job->{target}} = 1;
                    }

                    # Mark source file deps as completed (they aren't child jobs and exist on disk)
                    for my $job (@child_jobs) {
                        for my $dep (@{$job->{deps}}) {
                            next if exists $child_targets{$dep};
                            next if exists $completed_targets{$dep};
                            my $dep_path = $dep =~ m{^/} ? $dep : "$job->{exec_dir}/$dep";
                            if (-e $dep_path) {
                                $completed_targets{$dep} = 1;
                                $in_progress{$dep} = "done";
                            }
                        }
                    }

                    # Compute layers: iterate until stable since deps may reference
                    # other child jobs processed in arbitrary hash-key order.
                    # First pass: assign initial layers
                    for my $job (@child_jobs) {
                        my $layer = compute_target_layer([@{$job->{deps}}, @{$job->{order_only_deps} || []}]);
                        $job->{layer} = $layer;
                        $target_layer{$job->{target}} = $layer;
                    }
                    # Iterate until stable
                    # (a job's layer rises at most once for each job below
                    # it; more passes than that mean a ring of prerequisites,
                    # where every pass raises the layers again, for ever)
                    my $layer_changed = 1;
                    my $passes = @child_jobs + 1;
                    while ($layer_changed && $passes-- > 0) {
                        $layer_changed = 0;
                        for my $job (@child_jobs) {
                            my $new_layer = compute_target_layer([@{$job->{deps}}, @{$job->{order_only_deps} || []}]);
                            if ($new_layer != $job->{layer}) {
                                $job->{layer} = $new_layer;
                                $target_layer{$job->{target}} = $new_layer;
                                $layer_changed = 1;
                            }
                        }
                    }
                    # Assign to layer arrays
                    for my $job (@child_jobs) {
                        my $layer = $job->{layer};
                        $max_dispatch_layer = $layer if $layer > $max_dispatch_layer;
                        $job_layers[$layer] //= [];
                        push @{$job_layers[$layer]}, $job;
                        print STDERR "Child job '$job->{target}' assigned to layer $layer\n" if $ENV{SMAK_DEBUG};
                        # Jobs depending on it must wait for it, not see the old
                        # file (the layer gate is lifted while relays run)
                        $in_progress{$job->{target}} //= 'queued';
                    }

                    # Check needs_rebuild: skip up-to-date targets
                    # Two-pass: first find targets that need rebuild based on file timestamps,
                    # then propagate - any target whose dep will be rebuilt also needs rebuild.
                    my %needs_build;
                    my %child_by_target = map { $_->{target} => $_ } @child_jobs;
                    for my $job (@child_jobs) {
                        # Targets whose command is a recursive make always need rebuild —
                        # they are entry points (like CMake's .dir/all stamp files) that
                        # trigger sub-builds.  Skipping them loses the entire sub-build.
                        # .PHONY targets (zstd: `libzstd.a: ; +$(MAKE) $@ BUILD_DIR=..`)
                        # always run, even when a file of that name exists.
                        # ALWAYS: it has a missing `FORCE:` prerequisite
                        if ($job->{phony} || $job->{always} || is_recursive_make($job->{command})
                            || runs_sub_make($job->{command})) {
                            $needs_build{$job->{target}} = 1;
                            next;
                        }

                        # Child relay targets/deps may be absolute (qualified with exec_dir)
                        my $target_path = $job->{target} =~ m{^/} ? $job->{target} : "$job->{exec_dir}/$job->{target}";
                        unless (-e $target_path) {
                            # A missing intermediate file is made only if something
                            # that needs it is remade (decided below)
                            next if $intermediate_jobs{$job->{target}};
                            $needs_build{$job->{target}} = 1;  # Doesn't exist → needs build
                            next;
                        }
                        my $target_mtime = (Time::HiRes::stat($target_path))[9];
                        DEP: for my $dep (@{$job->{deps}}) {
                            my $dep_path = $dep =~ m{^/} ? $dep : "$job->{exec_dir}/$dep";
                            my @check = ($dep_path);
                            if (!-e $dep_path && $intermediate_jobs{$dep} && $child_by_target{$dep}) {
                                # missing intermediate: its own prerequisites count
                                my $ij = $child_by_target{$dep};
                                @check = map { m{^/} ? $_ : "$ij->{exec_dir}/$_" } @{$ij->{deps} || []};
                            }
                            for my $c (@check) {
                                next unless -e $c;
                                my $dep_mtime = (Time::HiRes::stat($c))[9];
                                if ($dep_mtime > $target_mtime) {
                                    $needs_build{$job->{target}} = 1;
                                    last DEP;
                                }
                            }
                        }
                    }

                    # Missing intermediates that a remade target needs are made first
                    my $more = 1;
                    while ($more) {
                        $more = 0;
                        for my $job (@child_jobs) {
                            next unless $needs_build{$job->{target}};
                            for my $dep (@{$job->{deps}}, @{$job->{order_only_deps} || []}) {
                                next unless $intermediate_jobs{$dep} && $child_by_target{$dep} && !$needs_build{$dep};
                                my $dp = $dep =~ m{^/} ? $dep : "$job->{exec_dir}/$dep";
                                next if -e $dp;
                                $needs_build{$dep} = 1;
                                $more = 1;
                            }
                        }
                    }

                    # Propagate: if any dep is being rebuilt, this target needs rebuild too
                    my $changed = 1;
                    while ($changed) {
                        $changed = 0;
                        for my $job (@child_jobs) {
                            next if $needs_build{$job->{target}};
                            for my $dep (@{$job->{deps}}) {
                                # being (re)built by an earlier job counts too
                                my $ip = $in_progress{$dep} // '';
                                if ($needs_build{$dep} || (!$child_targets{$dep} && $ip ne '' && $ip ne 'done'
                                                           && $ip ne 'failed' && !$completed_targets{$dep})) {
                                    $needs_build{$job->{target}} = 1;
                                    # decided again by the times once $dep is made
                                    $job->{recheck_after_deps} = 1;
                                    $changed = 1;
                                    last;
                                }
                            }
                        }
                    }

                    my @to_remove;
                    for my $job (@child_jobs) {
                        unless ($needs_build{$job->{target}}) {
                            print STDERR "Child job '$job->{target}' is up-to-date, skipping\n" if $ENV{SMAK_DEBUG};
                            push @to_remove, $job->{target};
                            $completed_targets{$job->{target}} = 1;
                            $in_progress{$job->{target}} = "done";
                            # Also mark complete in child tracking — use the job's
                            # owning socket, not the socket that triggered this
                            # post-processing (multiple child relays may have
                            # submitted jobs that are processed together).
                            my $owning = $target_to_child{$job->{target}};
                            if ($owning && exists $child_job_targets{$owning}) {
                                delete $child_job_targets{$owning}{$job->{target}};
                                # Also clean up sibling targets produced by this job
                                if (exists $child_target_siblings{$job->{target}}) {
                                    for my $sib (@{$child_target_siblings{$job->{target}}}) {
                                        delete $child_job_targets{$owning}{$sib};
                                        $completed_targets{$sib} = 1;
                                        $in_progress{$sib} = "done";
                                        delete $target_to_child{$sib};
                                    }
                                    delete $child_target_siblings{$job->{target}};
                                }
                            }
                            delete $target_to_child{$job->{target}};
                        }
                    }

                    # Remove up-to-date jobs from queues
                    if (@to_remove) {
                        my %remove_set = map { $_ => 1 } @to_remove;
                        @job_queue = grep { !($remove_set{$_->{target}}) } @job_queue;
                        for my $layer_ref (@job_layers) {
                            next unless $layer_ref;
                            @$layer_ref = grep { !($remove_set{$_->{target}}) } @$layer_ref;
                        }
                        print STDERR "Removed " . scalar(@to_remove) . " up-to-date child jobs\n" if $ENV{SMAK_DEBUG};

                        # Check if up-to-date removal completed any child relay.
                        # Must check ALL child sockets, not just the current one,
                        # because post-processing handles jobs from all relays.
                        my @completed_children;
                        for my $cs (@child_sockets) {
                            if ($child_all_submitted{$cs} &&
                                (!exists $child_job_targets{$cs} || !keys %{$child_job_targets{$cs}})) {
                                push @completed_children, $cs;
                            }
                        }
                        for my $cs (@completed_children) {
                            my $child_exit = $child_exit_codes{$cs} || 0;
                            print STDERR "All child jobs up-to-date, sending CHILD_COMPLETE $child_exit\n" if $ENV{SMAK_DEBUG};
                            print $cs "CHILD_COMPLETE $child_exit\n";
                            $cs->flush();
                            $select->remove($cs);
                            @child_sockets = grep { $_ != $cs } @child_sockets;
                            delete $child_job_targets{$cs};
                            delete $child_exit_codes{$cs};
                            delete $child_all_submitted{$cs};
                            close($cs);
                        }
                    }
                }

                # Advance dispatch layer past empty layers (up-to-date removal may have cleared lower layers)
                while ($current_dispatch_layer <= $max_dispatch_layer) {
                    my $layer_ref = $job_layers[$current_dispatch_layer];
                    last if $layer_ref && @$layer_ref > 0;  # Found a layer with jobs
                    $current_dispatch_layer++;
                }
                # Pre-execute pure-builtin child jobs (like "mkdir dep") before
                # dispatching worker jobs.  This ensures setup targets complete
                # synchronously so worker jobs that depend on their side effects
                # (e.g., "mv *.d dep/") don't race.
                my @pre_exec_indices;
                for my $qi (0 .. $#job_queue) {
                    my $qj = $job_queue[$qi];
                    next unless $qj->{from_child} && $qj->{child_ready};
                    next unless defined $qj->{command} && $qj->{command} =~ /\S/;
                    next unless defined(try_execute_compound_builtin_check($qj->{command}));
                    # Check all deps are satisfied
                    my $all_ok = 1;
                    for my $dep (@{$qj->{deps} || []}) {
                        unless (exists $completed_targets{$dep} || -e ($dep =~ m{^/} ? $dep : "$qj->{exec_dir}/$dep")) {
                            $all_ok = 0;
                            last;
                        }
                    }
                    # order-only ones: made in this build, or there with no
                    # job queued or running for them
                    for my $dep (@{$qj->{order_only_deps} || []}) {
                        last unless $all_ok;
                        my $ip = $in_progress{$dep} // '';
                        next if $ip eq 'done' || exists $phony_ran_this_session{$dep};
                        $all_ok = 0 if $ip ne ''
                            || !-e ($dep =~ m{^/} ? $dep : "$qj->{exec_dir}/$dep")
                            || grep { $_->{target} eq $dep } @job_queue;
                    }
                    next unless $all_ok;
                    unshift @pre_exec_indices, $qi;  # reverse order for safe splice
                }
                for my $qi (@pre_exec_indices) {
                    my $qj = $job_queue[$qi];
                    my $saved_dir;
                    if ($qj->{dir} && $qj->{dir} ne '.') {
                        use Cwd 'getcwd';
                        $saved_dir = getcwd();
                        chdir($qj->{dir}) or undef $saved_dir;
                    }
                    my $exit;
                    {
                        local $builtin_before_hook = sub { echo_job_command($qj) };
                        $exit = try_execute_compound_builtin($qj->{command});
                    }
                    chdir($saved_dir) if defined $saved_dir;
                    echo_job_command($qj) if defined $exit;
                    if (defined $exit && $exit != 0) {
                        my $shown = $qj->{target};
                        $shown =~ s{^\Q$qj->{exec_dir}\E/}{} if $qj->{exec_dir};
                        my $msg = "$MKP: *** [$shown] Error $exit";
                        if ($master_socket) { print $master_socket "OUTPUT $msg\n"; $master_socket->flush(); }
                        else { print STDERR "$msg\n"; }
                    }
                    if (defined $exit && $exit == 0) {
                        $completed_targets{$qj->{target}} = 1;
                        $in_progress{$qj->{target}} = "done";
                        check_child_completion($qj->{target}, 0);
                        print STDERR "Pre-executed builtin child job '$qj->{target}'\n" if $ENV{SMAK_DEBUG};
                    } elsif (defined $exit) {
                        $in_progress{$qj->{target}} = "failed";
                        $failed_targets{$qj->{target}} = $exit;
                        check_child_completion($qj->{target}, $exit);
                    }
                    if (defined $exit) {
                        splice(@job_queue, $qi, 1);
                        my $jl = $qj->{layer} // 0;
                        if ($job_layers[$jl]) {
                            @{$job_layers[$jl]} = grep { $_->{target} ne $qj->{target} } @{$job_layers[$jl]};
                        }
                    }
                }

                # Dispatch all queued jobs after processing child submissions
                dispatch_jobs() if @job_queue > 0;

            } elsif (exists $builtin_fork_pipes{"$socket"}) {
                # Builtin fork child completion pipe
                my $info = delete $builtin_fork_pipes{"$socket"};
                my $bf_target = $info->{target};
                my $bf_pid = $info->{pid};
                my $bf_group = $info->{group};

                # Read exit code from pipe
                my $line = <$socket>;
                $select->remove($socket);
                close($socket);

                # Reap child process
                waitpid($bf_pid, 0);
                my $wait_exit = $? >> 8;

                # Determine exit code (prefer explicit EXIT message, fall back to waitpid)
                my $bf_exit_code;
                if (defined $line && $line =~ /^EXIT (\d+)/) {
                    $bf_exit_code = $1;
                } else {
                    $bf_exit_code = $wait_exit || 1;
                }

                print STDERR "Builtin fork child for '$bf_target' completed with exit code $bf_exit_code\n" if $ENV{SMAK_DEBUG};

                # If part of a parallel group, track group completion
                if ($bf_group && exists $builtin_fork_groups{$bf_group}) {
                    my $grp = $builtin_fork_groups{$bf_group};
                    $grp->{completed}++;
                    $grp->{max_exit} = $bf_exit_code if $bf_exit_code > $grp->{max_exit};

                    print STDERR "Builtin fork group '$bf_group': $grp->{completed}/$grp->{total} done (max_exit=$grp->{max_exit})\n" if $ENV{SMAK_DEBUG};

                    # If one failed and not keep_going, request stop
                    if ($bf_exit_code != 0 && !$stop_requested && note_job_failure()) {
                        $stop_requested = 1;
                        @job_queue = ();
                        print STDERR "$MKP: *** [$bf_target] Error $bf_exit_code\n";
                        fail_all_child_relays($bf_exit_code);
                    }

                    # Not all done yet - wait for remaining group members
                    if ($grp->{completed} < $grp->{total}) {
                        check_and_send_idle("builtin_fork group partial");
                        next;
                    }

                    # All done - use aggregate exit code for target completion
                    $bf_exit_code = $grp->{max_exit};
                    delete $builtin_fork_groups{$bf_group};
                }

                if ($bf_exit_code == 0) {
                    # Success - mark target complete
                    $completed_targets{$bf_target} = 1;
                    $in_progress{$bf_target} = "done";

                    if ($scanner_socket) {
                        print $scanner_socket "WATCH:$bf_target\n";
                        $scanner_socket->flush();
                    }

                    print $master_socket "JOB_COMPLETE $bf_target 0\n" if $master_socket;
                    check_child_completion($bf_target, 0);
                    check_and_send_idle("builtin_fork success");
                } else {
                    # Failure
                    $failed_targets{$bf_target} = $bf_exit_code;
                    $in_progress{$bf_target} = "failed";
                    $max_exit_code = $bf_exit_code if $bf_exit_code > $max_exit_code;

                    fail_dependent_composite_targets($bf_target, $bf_exit_code);
                    print $master_socket "JOB_COMPLETE $bf_target $bf_exit_code\n" if $master_socket;
                    check_child_completion($bf_target, $bf_exit_code);

                    if (!$stop_requested && note_job_failure()) {
                        $stop_requested = 1;
                        @job_queue = ();
                        print STDERR "$MKP: *** [$bf_target] Error $bf_exit_code\n";
                        fail_all_child_relays($bf_exit_code);
                    }
                    check_and_send_idle("builtin_fork failure");
                }

                # Builtin fork completion may unblock higher-layer jobs that were
                # waiting for this target.  Workers are already IDLE (they never
                # received these jobs), so no READY message will trigger dispatch.
                # Must explicitly dispatch here.
                dispatch_jobs() if @job_queue > 0;

            } elsif ($socket == $worker_server) {
                # New worker connecting
                my $worker = $worker_server->accept();
                if ($worker) {
                    $worker->autoflush(1);
                    # Disable Nagle's algorithm for low latency
                    use Socket qw(IPPROTO_TCP TCP_NODELAY);
                    setsockopt($worker, IPPROTO_TCP, TCP_NODELAY, 1);

                    # Read READY signal from worker
                    my $ready_msg = <$worker>;
                    chomp $ready_msg if defined $ready_msg;
                    if ($ready_msg eq 'READY') {
                        $select->add($worker);
                        push @workers, $worker;
                        $worker_status{$worker} = {ready => 0, task_id => 0};
                        warn "Worker connected during runtime\n" if $ENV{SMAK_DEBUG};

                        # Send environment to new worker
                        print $worker "ENV_START\n";
                        for my $key (keys %worker_env) {
                            print $worker "ENV $key=$worker_env{$key}\n";
                        }
                        print $worker "ENV_END\n";

                        # Now worker is ready
                        $worker_status{$worker}{ready} = 1;
                        vprint "Runtime worker environment sent, now ready\n";
                    } else {
                        warn "Worker connected but didn't send READY, got: $ready_msg\n";
                        close($worker);
                    }
                }

            } elsif ($socket == $observer_server) {
                # New observer connecting
                my $observer = $observer_server->accept();
                if ($observer) {
                    $observer->autoflush(1);
                    $select->add($observer);
                    push @observers, $observer;
                    print STDERR "Observer connected\n";
                    # Send current status
                    send_status($observer);
                }

            } elsif (grep { $_ == $socket } @observers) {
                # Observer sent command
                my $line = <$socket>;
                unless (defined $line) {
                    # Observer disconnected
                    print STDERR "Observer disconnected\n";
                    $select->remove($socket);
                    @observers = grep { $_ != $socket } @observers;
                    next;
                }
                chomp $line;

                if ($line eq 'STATUS') {
                    send_status($socket);
                } elsif ($line eq 'QUIT') {
                    close($socket);
                    $select->remove($socket);
                    @observers = grep { $_ != $socket } @observers;
                }

            } elsif ($scanner_socket && $socket == $scanner_socket) {
                # Scanner (smak-scan) event - same protocol as FUSE but with paths directly
                my $line = <$socket>;
                unless (defined $line) {
                    # Scanner disconnected (normal at shutdown, only log in debug mode)
                    print STDERR "Scanner disconnected\n" if $ENV{SMAK_DEBUG};
                    $select->remove($scanner_socket);
                    $scanner_socket = undef;
                    next;
                }
                chomp $line;

                # Parse scanner event: OP:PID:path
                if ($line =~ /^(DELETE|CREATE|MODIFY):(\d+):(.+)$/) {
                    my ($op, $pid, $path) = ($1, $2, $3);
                    print STDERR "Scanner: $op $path\n" if $ENV{SMAK_DEBUG};

                    # Get basename for matching
                    my $basename = $path;
                    $basename =~ s{^.*/}{};

                    if ($op eq 'DELETE') {
                        # File was deleted - mark as stale
                        delete $completed_targets{$basename};
                        delete $completed_targets{$path};
                        delete $in_progress{$basename};
                        delete $in_progress{$path};
                        $stale_targets_cache{$basename} = time();
                    }
                    # CREATE and MODIFY are tracked but don't need special handling
                    # (the file exists now, needs_rebuild check will happen at build time)
                }

            } elsif ($fuse_socket && $socket == $fuse_socket) {
                # FUSE filesystem event
                my $line = <$socket>;
                unless (defined $line) {
                    # FUSE monitor disconnected
                    vprint "FUSE monitor disconnected\n";
                    $select->remove($fuse_socket);
                    $fuse_socket = undef;
                    next;
                }
                chomp $line;

                # Parse FUSE event: OP:PID:INODE or INO:INODE:PATH
                if ($line =~ /^(\w+):(\d+):(.+)$/) {
                    my ($op, $arg1, $arg2) = ($1, $2, $3);

                    if ($op eq 'INO') {
                        # Path resolution response: INO:inode:path
                        # Path from FUSE is relative to mount root, convert to full path
                        my ($inode, $fuse_path) = ($arg1, $arg2);

                        # Convert mount-relative path to full path
                        my $full_path = $fuse_path;
                        if ($fuse_mountpoint && $fuse_path =~ m{^/}) {
                            # Remove leading slash and prepend mountpoint
                            $fuse_path =~ s{^/}{};
                            $full_path = "$fuse_mountpoint/$fuse_path";
                        }

                        $inode_cache{$inode} = $full_path;
                        delete $pending_path_requests{$inode};

                        # Track modification with full path
                        $file_modifications{$full_path} ||= {workers => [], last_op => time()};
                        print STDERR "FUSE: $full_path (inode $inode, mount-relative: $fuse_path)\n" if $ENV{SMAK_DEBUG};

                        # Send watch notification if client is watching AND file is build-relevant
                        if ($watch_client && is_build_relevant($full_path)) {
                            print $watch_client "WATCH:$full_path\n";
                        }

                    } else {
                        # File operation: OP:pid:inode
                        my ($pid, $inode) = ($arg1, $arg2);

                        # Request path if we don't have it cached
                        if (!exists $inode_cache{$inode} && !exists $pending_path_requests{$inode}) {
                            print $fuse_socket "PATH:$inode\n";
                            $pending_path_requests{$inode} = 1;
                        }

                        # Track operation (path will be resolved asynchronously)
                        if (exists $inode_cache{$inode}) {
                            my $path = $inode_cache{$inode};
                            $file_modifications{$path} ||= {workers => [], last_op => time()};
                            push @{$file_modifications{$path}{workers}}, $pid
                                unless grep { $_ == $pid } @{$file_modifications{$path}{workers}};
                            $file_modifications{$path}{last_op} = time();

                            # Print debug message only if different from last one (suppress consecutive duplicates)
                            if ($ENV{SMAK_DEBUG}) {
                                my $debug_msg = "FUSE: $op $path by PID $pid";
                                if ($debug_msg ne $last_fuse_debug_msg) {
                                    print STDERR "$debug_msg\n";
                                    $last_fuse_debug_msg = $debug_msg;
                                }
                            }

                            # Send watch notification if client is watching AND file is build-relevant
                            if ($watch_client && is_build_relevant($path)) {
                                print $watch_client "WATCH:$path\n";
                            }

                            # For DELETE, RENAME, or WRITE operations, handle stale targets
                            if ($op eq 'DELETE' || $op eq 'RENAME' || $op eq 'WRITE') {
                                # Get basename for matching
                                my $basename = $path;
                                $basename =~ s{^.*/}{};  # Get just the filename

                                # Clear the file from completed targets if it was deleted or renamed
                                # RENAME happens when 'rm' command moves file to .prev backup
                                if ($op eq 'DELETE' || $op eq 'RENAME') {
                                    delete $completed_targets{$basename};
                                    delete $completed_targets{$path};
                                    delete $in_progress{$basename};
                                    delete $in_progress{$path};
                                    $stale_targets_cache{$basename} = time();
                                }

                                # Only auto-clear failed targets if fuse_auto_clear is enabled
                                # (disabled with 'unwatch', events still collected for manual rescan)
                                if ($fuse_auto_clear) {
                                    # Clear failed targets that now need rebuilding due to this file change
                                    for my $target (keys %failed_targets) {
                                        # Check if target needs rebuilding (considers all dependencies recursively)
                                        if (needs_rebuild($target)) {
                                            delete $failed_targets{$target};
                                            delete $in_progress{$target};
                                            print STDERR "FUSE: Cleared failed target '$target' (affected by $op on '$path')\n" if $ENV{SMAK_DEBUG};
                                        }
                                    }

                                    # Clear failed composite targets in in_progress
                                    for my $target (keys %in_progress) {
                                        if ($in_progress{$target} eq 'failed') {
                                            # Check if target needs rebuilding (considers all dependencies recursively)
                                            if (needs_rebuild($target)) {
                                                delete $in_progress{$target};
                                                delete $failed_targets{$target};
                                                print STDERR "FUSE: Cleared failed composite target '$target' (affected by $op on '$path')\n" if $ENV{SMAK_DEBUG};
                                            }
                                        }
                                    }

                                    # Clear completed targets that now need rebuilding due to this file change
                                    # This handles cases like: main.o deleted -> ivl needs rebuilding
                                    for my $target (keys %completed_targets) {
                                        # Check if target needs rebuilding (considers all dependencies recursively)
                                        if (needs_rebuild($target)) {
                                            delete $completed_targets{$target};
                                            delete $in_progress{$target};
                                            print STDERR "FUSE: Cleared completed target '$target' (affected by $op on '$path')\n" if $ENV{SMAK_DEBUG};
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

            } else {
                # Worker sent us something - drain all available messages
                # (Perl's buffered I/O may have multiple lines ready but select only sees kernel buffer)
                $socket->blocking(0);
                # Suppress "readline on closed filehandle" if the worker
                # disconnects mid-drain — the loop's while-undef ends naturally.
                no warnings 'closed';
                while (my $line = <$socket>) {
                    chomp $line;
                    print STDERR "DEBUG: Worker read line: '$line'\n" if $ENV{SMAK_DEBUG};

                if ($line eq 'READY') {
                    # Worker is ready for a job
                    $worker_status{$socket}{ready} = 1;
                    my $dispatched = dispatch_jobs(1);  # Try to dispatch one job
                    if ($dispatched) {
                        vprint "Worker received next job\n";
                    } else {
                        vprint "Worker ready (no jobs)\n";
                        # Worker is ready but no work to give - check if we're all done
                        check_and_send_idle("main READY");
                    }

                } elsif ($line =~ /^IDLE(?: ([\d.]+))?$/) {
                    # Worker sending periodic IDLE heartbeat with timestamp - confirms it's truly idle
                    my $idle_time = $1 // Time::HiRes::time();
                    print STDERR "GOT-IDLE from worker\n" if $ENV{SMAK_IDLE_DEBUG};
                    # Only mark ready if worker doesn't have an active task
                    my $task_id = $worker_status{$socket}{task_id};
                    if (!$task_id || !exists $running_jobs{$task_id}) {
                        $worker_status{$socket}{ready} = 1;
                        $worker_status{$socket}{idle_since} = $idle_time;
                    }
                    # Check if all workers are idle and no work remains
                    check_and_send_idle("worker IDLE heartbeat");

                } elsif ($line =~ /^TASK_START (\d+)$/) {
                    my $task_id = $1;
                    # Mark task as actually running (not just dispatched)
                    if (exists $running_jobs{$task_id}) {
                        $running_jobs{$task_id}{started} = 1;
                    }
                    print STDERR "Task $task_id started\n" if $ENV{SMAK_DEBUG};

                } elsif ($line =~ /^OUTPUT (.*)$/) {
                    my $output = $1;
                    print STDERR "DEBUG OUTPUT: master_socket=" . (defined $master_socket ? "SET" : "UNDEF") . "\n" if $ENV{SMAK_DEBUG};
                    # Capture output for the task running on this worker
                    if (exists $worker_status{$socket}{task_id}) {
                        my $task_id = $worker_status{$socket}{task_id};
                        if (exists $running_jobs{$task_id}) {
                            push @{$running_jobs{$task_id}{output}}, $output;
                        }
                    }
                    # Forward to attached master client, or print locally if standalone
                    if ($master_socket) {
                        # Master client connected - forward output and let it handle display
                        print STDERR "DEBUG OUTPUT: forwarding to master_socket\n" if $ENV{SMAK_DEBUG};
                        print $master_socket "OUTPUT $output\n";
                        $master_socket->flush();
                    } else {
                        # Standalone job master - print to stdout directly
                        # Skip stomp_prompt in dry-run mode (no spinner to clear)
                        print STDERR "DEBUG OUTPUT: printing to stdout (dry_run=$dry_run_mode)\n" if $ENV{SMAK_DEBUG};
                        if ($dry_run_mode) {
                            print "$output\n";
                        } else {
                            print $stomp_prompt . "$output\n";
                        }
                        STDOUT->flush();
                    }

                } elsif ($line =~ /^ERROR (.*)$/) {
                    my $error = $1;
                    my $task_id = $worker_status{$socket}{task_id} || 'NONE';
                    # Capture error for the task running on this worker
                    if (exists $worker_status{$socket}{task_id}) {
                        my $tid = $worker_status{$socket}{task_id};
                        if (exists $running_jobs{$tid}) {
                            push @{$running_jobs{$tid}{output}}, "ERROR: $error";
                        }
                    }
                    # Always print to stderr (job master's stderr is inherited from parent)
                    print STDERR "ERROR: $error\n";
                    print STDERR "  [DEBUG: from task_id=$task_id, socket=$socket]\n" if $ENV{SMAK_DEBUG};
                    # Also forward to attached clients if any
                    print $master_socket "ERROR $error\n" if $master_socket;

                } elsif ($line =~ /^WARN (.*)$/) {
                    my $warning = $1;
                    # Always print to stderr (job master's stderr is inherited from parent)
                    print STDERR "WARN: $warning\n";
                    # Also forward to attached clients if any
                    print $master_socket "WARN $warning\n" if $master_socket;

                } elsif ($line =~ /^TASK_RETURN (\d+)(.*)$/) {
                    my $task_id = $1;
                    my $reason = $2 || '';
                    $reason =~ s/^\s+//;  # Trim leading whitespace

		    if ($reason =~ /not\s+ready/i) {
			send_env($socket);
		    }
		    
                    # Worker is returning a task (doesn't want to execute it)
                    if (exists $running_jobs{$task_id}) {
                        my $job = $running_jobs{$task_id};
                        vprint "Worker returning task $task_id ($job->{target}): $reason\n";

                        # Re-queue the job
                        unshift @job_queue, $job;  # Add to front of queue

                        # Remove from running jobs
                        delete $running_jobs{$task_id};

                        # Mark worker as ready
                        $worker_status{$socket}{ready} = 7;

                        # Try to dispatch to another worker
                        dispatch_jobs();
                    }

                } elsif ($line =~ /^TASK_DECOMPOSE (\d+)$/) {
                    my $task_id = $1;

                    # Worker wants to decompose this task into subtasks
                    if (exists $running_jobs{$task_id}) {
                        my $job = $running_jobs{$task_id};
                        my $target = $job->{target};

                        vprint "Worker decomposing task $task_id ($target)\n";

                        # Read subtargets from worker
                        my @subtargets;
                        while (my $sub_line = <$socket>) {
                            chomp $sub_line;
                            last if $sub_line eq 'DECOMPOSE_END';
                            push @subtargets, $sub_line;
                        }

                        if (@subtargets) {
                            print STDERR "  Decomposed into " . scalar(@subtargets) . " subtargets\n";

                            # Queue each subtarget
                            for my $subtarget (@subtargets) {
                                # Get build command for subtarget
                                my $sub_key = "$makefile\t$subtarget";
                                my $sub_cmd;
                                if (exists $pseudo_rule{$sub_key}) {
                                    $sub_cmd = $pseudo_rule{$sub_key};
                                } elsif (exists $fixed_rule{$sub_key}) {
                                    $sub_cmd = $fixed_rule{$sub_key};
                                } elsif (exists $pattern_rule{$sub_key}) {
                                    $sub_cmd = $pattern_rule{$sub_key};
                                } else {
                                    $sub_cmd = "cd $job->{dir} && make $subtarget";
                                }

                                # Check if any command line has @ prefix
                                my $sub_silent = 0;
                                for my $line (split /\n/, $sub_cmd) {
                                    next unless $line =~ /\S/;
                                    my $trimmed = $line;
                                    $trimmed =~ s/^\s+//;
                                    if ($trimmed =~ /^[+-]*@/) {
                                        $sub_silent = 1;
                                        last;
                                    }
                                }

                                # Subtasks inherit parent's layer
                                my $sub_layer = $job->{layer} // 0;
                                my $sub_job = {
                                    target => $subtarget,
                                    dir => $job->{dir},
                                    exec_dir => $job->{exec_dir} || $job->{dir},
                                    command => $sub_cmd,
                                    silent => $sub_silent,
                                    layer => $sub_layer,
                                };
                                add_job_to_layer($sub_job, $sub_layer);
                                print STDERR "    Queued: $subtarget (layer $sub_layer)\n";
                            }

                            # Remove original task from running jobs
                            delete $running_jobs{$task_id};

                            # Mark worker as ready
                            $worker_status{$socket}{ready} = 7;

                            # Dispatch the new subtasks
                            dispatch_jobs();
                        } else {
                            print STDERR "  Warning: No subtargets provided, task will continue\n";
                        }
                    }

                } elsif ($line =~ /^TASK_END (\d+) (\d+)$/) {
                    my ($task_id, $exit_code) = ($1, $2);
                    my $job = $running_jobs{$task_id};

                    # Don't mark ready here - wait for READY message
                    delete $running_jobs{$task_id};

                    # If job was already removed (e.g., by cancel), skip processing
                    unless ($job) {
                        print STDERR "Task $task_id ended but already removed (cancelled?)\n" if $ENV{SMAK_DEBUG};
                        next;
                    }

                    # Track successfully completed targets to avoid rebuilding
                    if ($exit_code == 0 && $job->{target}) {
                        # If this is a clean-like target, detect rm commands and mark removed files as stale
                        if ($job->{command} && $job->{command} =~ /\brm\b/) {
                            # Extract rm commands and expand wildcards
                            my $cmd = $job->{command};
                            my $dir = $job->{dir} || '.';

                            # Find all rm commands (handle both "rm file" and "rm -rf file")
                            while ($cmd =~ /\brm\s+(?:-[a-z]+\s+)*([^\s;&|]+(?:\s+[^\s;&|]+)*)/g) {
                                my $args = $1;
                                # Split arguments and expand each one
                                for my $arg (split /\s+/, $args) {
                                    next if $arg =~ /^-/;  # Skip flags

                                    # Expand wildcards using glob
                                    my @expanded;
                                    if ($arg =~ /[*?\[]/) {
                                        # Has wildcards - expand them
                                        my $full_pattern = $arg =~ m{^/} ? $arg : "$dir/$arg";
                                        @expanded = glob($full_pattern);
                                    } else {
                                        # No wildcards - use as-is
                                        @expanded = ($arg =~ m{^/} ? $arg : "$dir/$arg");
                                    }

                                    # Mark each expanded file as removed
                                    for my $file (@expanded) {
                                        # Extract just the filename for target matching
                                        my $target_name = $file;
                                        $target_name =~ s{^\Q$dir\E/}{};  # Remove dir prefix

                                        if (exists $completed_targets{$target_name}) {
                                            delete $completed_targets{$target_name};
                                            delete $in_progress{$target_name};  # Also clear from in_progress
                                            $stale_targets_cache{$target_name} = time();
                                            print STDERR "Detected rm of '$target_name' - marked as stale\n" if $ENV{SMAK_DEBUG};
                                        }
                                    }
                                }
                            }
                        }

                        # Check if this looks like a phony target (doesn't produce a file)
                        # Phony targets typically have no extension or are common make targets
                        my $target = $job->{target};
                        my $looks_like_file = $target =~ /\.[a-zA-Z0-9]+$/ ||  # has extension
                                              $target =~ /\// ||                # has path separator
                                              $target =~ /^lib.*\.a$/ ||        # library file
                                              $target =~ /^.*\.so(\.\d+)*$/;    # shared library

                        # Common phony targets that don't produce files
                        my $is_common_phony = $target =~ /^(all|clean|install|test|check|depend|dist|
                                                            distclean|maintainer-clean|mostlyclean|
                                                            cmake_check_build_system|help|list|
                                                            package|preinstall|rebuild_cache|edit_cache)$/x;

                        # CMake-style phony targets: *.dir/all, *.dir/depend, *.dir/build, */all, */clean
                        my $is_cmake_phony = $target =~ m{/(all|clean|depend|build|fast|rule)$};

                        # touch_nocreate commands don't create files, just touch existing ones
                        my $is_touch_nocreate = $job->{command} && $job->{command} =~ /touch_nocreate/;

                        # Only verify file existence for targets that look like real files
                        # Skip verification in dry-run mode since files aren't actually created
                        my $should_verify = $looks_like_file && !$is_common_phony && !$is_cmake_phony && !$is_touch_nocreate && !$dry_run_mode;

                        if (!$should_verify || verify_target_exists($job->{target}, $job->{dir})) {
                            $completed_targets{$job->{target}} = 1;
                            $in_progress{$job->{target}} = "done";
                            print STDERR "Task $task_id completed successfully: $job->{target}\n" if $ENV{SMAK_DEBUG};

                            # Execute post-build hook if defined for this target
                            if (exists $post_build{$job->{target}}) {
                                my $post_cmd = $post_build{$job->{target}};
                                warn "DEBUG: Running post-build for '$job->{target}': $post_cmd\n" if $ENV{SMAK_DEBUG};
                                my $post_exit = execute_builtin($post_cmd);
                                if (!defined $post_exit) {
                                    # Not a builtin, run as shell command
                                    $post_exit = system($post_cmd);
                                }
                                if ($post_exit != 0) {
                                    warn "Post-build hook failed for $job->{target}: $post_cmd\n";
                                }
                            }

                            # If this job has siblings (multi-output pattern rule), mark them as complete too
                            # Siblings can come from $job->{siblings} OR from compound target name (a&b format)
                            my @siblings_to_mark;
                            if ($job->{siblings} && @{$job->{siblings}} > 1) {
                                @siblings_to_mark = @{$job->{siblings}};
                            } elsif ($job->{target} =~ /&/) {
                                # Compound target name encodes siblings: parse.cc&parse.h
                                @siblings_to_mark = split(/&/, $job->{target});
                            }
                            if (@siblings_to_mark > 1) {
                                for my $sibling (@siblings_to_mark) {
                                    next if $sibling eq $job->{target};  # Don't double-mark self
                                    $completed_targets{$sibling} = 1;
                                    $in_progress{$sibling} = "done";
                                    print STDERR "DEBUG: Marking sibling '$sibling' as complete (created with '$job->{target}')\n" if $ENV{SMAK_DEBUG};
                                }
                            }
                        } else {
                            # GNU make does not require a recipe to create its target.
                            warn "smak: '$job->{target}' was not created by its recipe\n" if $ENV{SMAK_DEBUG};
                            $completed_targets{$job->{target}} = 1;
                            $in_progress{$job->{target}} = "done";
                        }
                    }

                    # Handle successful completion
                    if ($exit_code == 0 && $job->{target} && $completed_targets{$job->{target}}) {
                        # ASSERTION: Verify successful job produced a valid target
                        # Only run expensive checks when debugging enabled (to avoid performance impact)
                        if (ASSERTIONS_ENABLED && $ENV{SMAK_DEBUG}) {
                            my $target = $job->{target};

                            # Check if this is a phony target
                            my $is_phony_target = 0;

                            # 1. Check .PHONY declarations in pseudo_deps
                            my $phony_key = "$makefile\t.PHONY";
                            if (exists $pseudo_deps{$phony_key}) {
                                my @phony_targets = @{$pseudo_deps{$phony_key}};
                                $is_phony_target = 1 if grep { $_ eq $target } @phony_targets;
                            }

                            # 2. Check for common phony target names
                            if (!$is_phony_target && is_conventional_phony($target)) {
                                $is_phony_target = 1;
                            }

                            # 3. Check for automake-style phony targets (clean-*, install-*, mostlyclean-*, etc.)
                            if (!$is_phony_target && $target =~ /^(clean|install|uninstall|mostlyclean|distclean|maintainer-clean)-/) {
                                $is_phony_target = 1;
                            }

                            # 4. Check for CMake-style phony targets (*.dir/all, */build, */depend, etc.)
                            if (!$is_phony_target && $target =~ m{/(all|clean|depend|build|fast|rule)$}) {
                                $is_phony_target = 1;
                            }

                            # 5. Check pseudo_rule as fallback
                            if (!$is_phony_target) {
                                for my $key (keys %pseudo_rule) {
                                    if ($key =~ /\t\Q$target\E$/) {
                                        $is_phony_target = 1;
                                        last;
                                    }
                                }
                            }

                            if (!$is_phony_target && !$dry_run_mode) {
                                # Target file must exist (skip in dry-run since files aren't created)
                                # Use verify_target_exists which handles compound targets (x&y)
                                if (!verify_target_exists($target, $job->{dir})) {
                                    assert_or_die(0, "Target '$target' marked as successfully built but file(s) do not exist");
                                }

                                # Skip mtime checking for compound targets - too complex
                                next if $target =~ /&/;

                                # Get all dependencies for this target (excluding order-only deps)
                                # Since we don't have makefile in job hash, search all keys that end with this target
                                my @deps;

                                # Check fixed deps - search all keys
                                for my $key (keys %fixed_deps) {
                                    if ($key =~ /\t\Q$target\E$/) {
                                        my $deps_ref = $fixed_deps{$key};
                                        if (ref($deps_ref) eq 'ARRAY') {
                                            push @deps, @$deps_ref;
                                        } else {
                                            push @deps, split /\s+/, $deps_ref;
                                        }
                                    }
                                }

                                # Check pseudo deps - search all keys
                                for my $key (keys %pseudo_deps) {
                                    if ($key =~ /\t\Q$target\E$/) {
                                        my $deps_ref = $pseudo_deps{$key};
                                        if (ref($deps_ref) eq 'ARRAY') {
                                            push @deps, @$deps_ref;
                                        } else {
                                            push @deps, split /\s+/, $deps_ref;
                                        }
                                    }
                                }

                                # Verify target is newer than all dependencies
                                my $target_path = $target =~ m{^/} ? $target : "$job->{dir}/$target";
                                my $target_mtime = (stat($target_path))[9];
                                for my $dep (@deps) {
                                    next if $dep eq '';  # Skip empty deps
                                    my $dep_path = $dep =~ m{^/} ? $dep : "$job->{dir}/$dep";
                                    if (-e $dep_path) {
                                        my $dep_mtime = (stat($dep_path))[9];
                                        if ($target_mtime < $dep_mtime) {
                                            assert_or_die(0,
                                                "Target '$target' (mtime=$target_mtime) is older than dependency '$dep' (mtime=$dep_mtime) after successful build"
                                            );
                                        }
                                    }
                                }
                            }
                        }

                        # Clear from stale cache after successful build
                        if (exists $stale_targets_cache{$job->{target}}) {
                            delete $stale_targets_cache{$job->{target}};
                            warn "DEBUG[" . __LINE__ . "]: Cleared '$job->{target}' from stale cache after successful build\n" if $ENV{SMAK_DEBUG};
                        }

                        # Check if any pending composite targets can now complete
                        for my $comp_target (keys %pending_composite) {
                            my $comp = $pending_composite{$comp_target} or next;   # finished meanwhile
                            # Remove this completed target from pending deps
                            $comp->{deps} = [grep { $_ ne $job->{target} } @{$comp->{deps}}];

                            # If all dependencies done, complete the composite target
                            finish_composite($comp_target);
                        }
                    } else {
                        # Check if we should auto-retry this target
                        my $should_retry = 0;
                        my $retry_reason = "";

                        my $retry_count = $retry_counts{$job->{target}} || 0;
                        if ($job->{target} && $retry_count < $max_retries) {  # Check against max_retries
                            # Analyze captured output for retryable errors
                            my @output = $job->{output} ? @{$job->{output}} : ();

                            for my $line (@output) {
                                # Strip "ERROR: " prefix if present (we add this when capturing)
                                my $clean_line = $line;
                                $clean_line =~ s/^ERROR:\s*//;

                                # Strip ANSI color codes and formatting (bold, underline, etc.)
                                # Remove all ANSI escape sequences: \x1b[...m or \033[...m
                                $clean_line =~ s/\x1b\[[0-9;]*[a-zA-Z]//g;  # \x1b format
                                $clean_line =~ s/\033\[[0-9;]*[a-zA-Z]//g;  # \033 format (octal)

                                # Check for "No such file or directory" errors
                                if ($clean_line =~ /(fatal error|error):\s+(.+?):\s+No such file or directory/i) {
                                    my $missing_file = $2;
                                    $missing_file =~ s/^\s+|\s+$//g;  # Trim whitespace

                                    print STDERR "Auto-retry: detected missing file '$missing_file' for target '$job->{target}'\n" if $ENV{SMAK_DEBUG};

                                    # Check if file exists now (race condition resolved)
                                    my $file_path = $missing_file =~ m{^/} ? $missing_file : "$job->{dir}/$missing_file";
                                    if (-f $file_path) {
                                        $should_retry = 1;
                                        $retry_reason = "file '$missing_file' exists now (race condition)";
                                        print STDERR "Auto-retry: will retry because $retry_reason\n" if $ENV{SMAK_DEBUG};
                                        last;
                                    }

                                    # Check if the missing file matches auto-retry patterns
                                    if (!$should_retry && @auto_retry_patterns) {
                                        for my $pattern (@auto_retry_patterns) {
                                            # Convert glob pattern to regex
                                            my $regex = $pattern;
                                            $regex =~ s/\./\\./g;  # Escape dots
                                            $regex =~ s/\*/[^\/]*/g;  # * matches non-slash chars
                                            $regex =~ s/\?/./g;     # ? matches single char
                                            if ($missing_file =~ /^$regex$/ || $missing_file =~ /$regex$/) {
                                                $should_retry = 1;
                                                $retry_reason = "missing file '$missing_file' matches pattern '$pattern'";
                                                print STDERR "Auto-retry: will retry because $retry_reason\n" if $ENV{SMAK_DEBUG};
                                                last;
                                            }
                                        }
                                    }

                                    last if $should_retry;  # Found a retryable error
                                }

                                # Check for linker "cannot find" errors (e.g., "ld: cannot find parse.o")
                                if (!$should_retry && $clean_line =~ /(?:ld|collect2|link).*:\s*cannot find\s+(.+?)(?:\s*:|$)/i) {
                                    my $missing_file = $1;
                                    $missing_file =~ s/^\s+|\s+$//g;  # Trim whitespace
                                    $missing_file =~ s/^-l//;  # Remove -l prefix if it's a library

                                    print STDERR "Auto-retry: detected linker missing file '$missing_file' for target '$job->{target}'\n" if $ENV{SMAK_DEBUG};

                                    # Try to unblock the missing file if it's stuck in queue
                                    # Clear it from failed state and in_progress so it can be retried
                                    my $was_blocked = 0;
                                    if (exists $failed_targets{$missing_file}) {
                                        print STDERR "Auto-retry: clearing failed state for '$missing_file' to allow rebuild\n" if $ENV{SMAK_DEBUG};
                                        delete $failed_targets{$missing_file};
                                        $was_blocked = 1;
                                    }
                                    if (exists $in_progress{$missing_file}) {
                                        print STDERR "Auto-retry: clearing in_progress state for '$missing_file' (was: $in_progress{$missing_file})\n" if $ENV{SMAK_DEBUG};
                                        delete $in_progress{$missing_file};
                                        $was_blocked = 1;
                                    }

                                    # Also check if the source file (.cc for .o) is stuck
                                    if ($missing_file =~ /^(.+)\.o$/) {
                                        my $base = $1;
                                        for my $ext ('.cc', '.cpp', '.c', '.C') {
                                            my $source = "$base$ext";
                                            if (exists $in_progress{$source}) {
                                                print STDERR "Auto-retry: clearing in_progress state for source '$source' (was: $in_progress{$source})\n" if $ENV{SMAK_DEBUG};
                                                delete $in_progress{$source};
                                                $was_blocked = 1;
                                            }
                                            if (exists $failed_targets{$source}) {
                                                print STDERR "Auto-retry: clearing failed state for source '$source'\n" if $ENV{SMAK_DEBUG};
                                                delete $failed_targets{$source};
                                                $was_blocked = 1;
                                            }
                                        }
                                    }

                                    # Don't dispatch immediately - this can cause race conditions
                                    # Instead, mark that we need to build this dependency after all jobs complete
                                    if ($was_blocked) {
                                        print STDERR "Auto-retry: unblocked '$missing_file', will build after current jobs complete\n" if $ENV{SMAK_DEBUG};
                                    }

                                    # Retry for linker errors - likely a parallel build race condition
                                    # The missing file might be queued or building in another worker
                                    $should_retry = 1;
                                    $retry_reason = "linker missing file '$missing_file' (likely parallel build race)";
                                    print STDERR "Auto-retry: will retry because $retry_reason\n" if $ENV{SMAK_DEBUG};
                                    last;
                                }
                            }

                            # If no intelligent retry detected, fall back to target pattern matching
                            if (!$should_retry && @auto_retry_patterns) {
                                for my $pattern (@auto_retry_patterns) {
                                    # Convert glob pattern to regex
                                    my $regex = $pattern;
                                    $regex =~ s/\./\\./g;  # Escape dots
                                    $regex =~ s/\*/[^\/]*/g;  # * matches non-slash chars
                                    $regex =~ s/\?/./g;     # ? matches single char
                                    if ($job->{target} =~ /^$regex$/ || $job->{target} =~ /$regex$/) {
                                        $should_retry = 1;
                                        $retry_reason = "matches pattern '$pattern'";
                                        last;
                                    }
                                }
                            }
                        }

                        if ($should_retry) {
                            # Retry this target
                            $retry_counts{$job->{target}}++;
                            print STDERR "Task $task_id FAILED: $job->{target} (exit code $exit_code) - AUTO-RETRYING ($retry_reason, attempt " . $retry_counts{$job->{target}} . ")\n";

                            # Clear from failed targets so it can be rebuilt
                            delete $failed_targets{$job->{target}};
                            delete $in_progress{$job->{target}};

                            # Check if target is already queued to prevent duplicates
                            my $already_queued = 0;
                            for my $queued_job (@job_queue) {
                                if ($queued_job->{target} eq $job->{target}) {
                                    $already_queued = 1;
                                    print STDERR "Auto-retry: target '$job->{target}' already in queue, skipping duplicate\n" if $ENV{SMAK_DEBUG};
                                    last;
                                }
                            }

                            # Re-queue the target only if not already queued
                            if (!$already_queued) {
                                # Use original layer for retry
                                my $retry_layer = $job->{layer} // 0;
                                my $retry_job = {
                                    target => $job->{target},
                                    dir => $job->{dir},
                                    exec_dir => $job->{exec_dir} || $job->{dir},
                                    command => $job->{command},
                                    silent => $job->{silent} || 0,
                                    layer => $retry_layer,
                                };
                                add_job_to_layer($retry_job, $retry_layer);
                                print STDERR "Auto-retry: re-queued '$job->{target}' to layer $retry_layer for retry\n" if $ENV{SMAK_DEBUG};
                            }

                            # Don't dispatch immediately - let dependencies build first
                            # The normal job dispatch cycle will handle it when dependencies are ready
                        } else {
                            # Mark as failed (no retry or retry exhausted)
                            if ($job->{target}) {
                                $in_progress{$job->{target}} = "failed";
                                $failed_targets{$job->{target}} = $exit_code;
                                $max_exit_code = $exit_code if $exit_code > $max_exit_code;
                            }
                            print STDERR "Task $task_id FAILED: $job->{target} (exit code $exit_code)\n" if $ENV{SMAK_DEBUG};

                            # Stop on failure unless keep_going is set
                            if (!$stop_requested && note_job_failure()) {
                                $stop_requested = 1;
                                @job_queue = ();  # Clear job queue
                                # Silently fail all pending composite targets (don't notify client)
                                for my $comp_target (keys %pending_composite) {
                                    $in_progress{$comp_target} = "failed";
                                    $failed_targets{$comp_target} = $exit_code;
                                }
                                %pending_composite = ();
                                print STDERR "$MKP: *** [" . job_err_target($job) . "] Error $exit_code\n"
                                    . delete_on_error($job->{target}, undef, $job->{pre_mtime});
                                # make waits for the jobs still running before it stops
                                print STDERR "$MKP: *** Waiting for unfinished jobs....\n" if grep { $_ ne $task_id } keys %running_jobs;
                                fail_all_child_relays($exit_code);
                            } elsif (!$stop_requested) {
                                # -k: the failure is reported and the build goes on
                                print STDERR "$MKP: *** [" . job_err_target($job) . "] Error $exit_code\n"
                                    . delete_on_error($job->{target}, undef, $job->{pre_mtime});
                                fail_dependent_composite_targets($job->{target}, $exit_code);
                            }
                        }
                    }

                    # Report to master
                    print $master_socket "JOB_COMPLETE $job->{target} $exit_code\n" if $master_socket;
                    check_child_completion($job->{target}, $exit_code);

                    # Clean up dispatch tracking
                    delete $currently_dispatched{$job->{target}} if exists $currently_dispatched{$job->{target}};

                    # Check if all work is done
                    check_and_send_idle("main TASK_END");

                    # Job completion may unblock dependent jobs for other ready
                    # workers.  Dispatch immediately rather than waiting for
                    # the next READY message from this worker.
                    dispatch_jobs() if @job_queue > 0;
                }
                } # end while loop for worker messages
                $socket->blocking(1);
            }
        }
    }
}

sub wait_for_jobs
{
    my $sts = 0;

    # Use pstree to find child processes, but handle failures gracefully
    if (!open(TREE, "pstree -p $$ 2>/dev/null |")) {
        # If pstree fails, just return - no children to wait for
        return 0;
    }

    while (defined(my $line = <TREE>)) {
        my $p=0;
        my @pid;
        while ($line =~ s/\((\d+)\)//) {
            next if $1 == $$;
            next if defined($detached_server_pid) && $1 == $detached_server_pid;
            $pid[$p++] = $1;
        }
        for $p (@pid) {
            # Skip if this PID doesn't exist or isn't our child
            next unless kill(0, $p);  # Check if process exists

            my $msg = "process: $p";
            if (open(CMD,"cat /proc/$p/cmdline 2>/dev/null | tr '\\0' ' ' |")) {
                my $cmd = <CMD>;
                close(CMD);
                if (defined $cmd) {
                    $msg = " command: $cmd [$p]";
                }
            }
            warn "Waiting for $msg\n" if $ENV{SMAK_DEBUG};

            # Use non-blocking wait first to check if child exists
            my $s = waitpid($p, 1);  # WNOHANG = 1
            if ($s == 0) {
                # Process still running, do blocking wait
                $s = waitpid($p, 0);
            }
            if ($s > 0) {
                $sts = $?;
            }
        }
    }
    close(TREE);

    return $sts;
}


# Tied STDOUT/STDERR for a job-master serving a master other than the process
# that started it: complete lines go to the master as OUTPUT messages (the
# master prints them); with no master connected they go to the original fd.
{
    package Smak::MasterOutput;
    sub TIEHANDLE { my ($class, $orig) = @_; return bless { orig => $orig, buf => '' }, $class; }
    sub PRINT {
        my $self = shift;
        my $text = join(defined $, ? $, : '', map { defined $_ ? $_ : '' } @_);
        $text .= $\ if defined $\;
        $self->{buf} .= $text;
        while ($self->{buf} =~ s/^([^\n]*)\n//) {
            my $line = $1;
            $line =~ s/\r|\e\[K//g;
            my $m = $Smak::master_socket;
            if ($m) { print {$m} "OUTPUT $line\n"; }
            else    { print {$self->{orig}} "$line\n"; }
        }
        return 1;
    }
    sub PRINTF { my $self = shift; my $fmt = shift; return $self->PRINT(sprintf($fmt, @_)); }
    sub WRITE  { my ($self, $buf, $len, $off) = @_; $self->PRINT(substr($buf, $off // 0, $len)); return $len; }
    sub FILENO { return fileno($_[0]{orig}); }
    sub BINMODE { return 1; }
    sub CLOSE  { return 1; }
    sub UNTIE  { my $self = shift; print {$self->{orig}} $self->{buf} if length $self->{buf}; }
}

# A detached job server outlives the client that started it: stop holding
# that client's terminal or pipe (a `$(smak -cli ...)` capture would never
# see EOF), and have workers and the scanner do the same.  Later clients get
# output through forward_output_to_master().
sub detach_stdio {
    our (@workers, $scanner_socket);
    for my $w (@workers) {
        print {$w} "STDIO_NULL\n" if $w;
    }
    print {$scanner_socket} "STDIO_NULL\n" if $scanner_socket;
    restore_output_from_master();
    open(STDIN, '<', '/dev/null');
    open(STDOUT, '>', '/dev/null');
    open(STDERR, '>', '/dev/null');
}

sub forward_output_to_master {
    return if tied(*STDOUT);
    open(my $out, '>&', \*STDOUT) or return;
    open(my $err, '>&', \*STDERR) or return;
    $out->autoflush(1);
    $err->autoflush(1);
    tie *STDOUT, 'Smak::MasterOutput', $out;
    tie *STDERR, 'Smak::MasterOutput', $err;
}

sub restore_output_from_master {
    untie *STDOUT if tied(*STDOUT);
    untie *STDERR if tied(*STDERR);
}

# Signal handlers - Ctrl-C just sets a flag
sub cancel_handler {
    warn "DEBUG: cancel_handler called, interactive=$interactive\n" if $ENV{SMAK_DEBUG};
    $SmakCli::cancel_requested = 2; # 1 if read Ctrl-C
    if (! $interactive) {
	# Shutdown the job server completely when not interactive
	if ($job_server_socket) {
	    print $job_server_socket "SHUTDOWN\n";
	    $job_server_socket->flush();
	    # Brief wait for acknowledgment
	    my $sel = IO::Select->new($job_server_socket);
	    if ($sel->can_read(1)) {
		my $response = <$job_server_socket>;
	    }
	    close($job_server_socket);
	}
	exit;
    }
};

$SIG{INT}  = sub { cancel_handler };
$SIG{USR1} = sub { interactive_debug };
$SIG{USR2} = sub { print STDERR Carp::confess( @_ ) };

1;  # Return true to indicate successful module load
