# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)

package PVE::BackupProvider::Plugin::Abr::Process;

# The processes the provider starts: secrets reach them on pipes rather than on command lines, and the tools of one
# backup run side by side with their output passed on line by line.
#
# Children stay in the task's process group, so stopping the task stops them too. They also get SIGTERM when the
# task's process itself dies, killed with SIGKILL alone for example, so that no tool keeps reading a VM's export or
# writing a backup that nobody registers. A child that must outlast a stop until the task has cleaned up after it, as
# nbdkit must until its kernel NBD device is detached, gets a process group of its own and ends with the task's
# process alone.

use strict;
use warnings;

use Exporter qw(import);
use Fcntl qw(F_GETFD F_SETFD FD_CLOEXEC);
use IO::Select;
use POSIX qw(SIGHUP SIGINT SIGKILL SIGQUIT SIGTERM SIG_BLOCK SIG_SETMASK WNOHANG);
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);

use PVE::Syscall;

our @EXPORT_OK = qw(secret_pipe spawn run_jobs);

# How long jobs get after a stop to end on the signal the task sent them, before they are sent one of their own, and
# before they are killed. $KILLED_WAIT is how long the end of a killed job is waited for: one that a share or a disk of
# the node holds in the kernel ends only once that lets it go, which may be never. Tests shorten all three.
our $STOP_GRACE = 5;
our $STOP_KILL = 60;
our $KILLED_WAIT = 60;

# How long the output of a job that has ended is read, for what a child it left behind still writes.
our $OUTPUT_WAIT = 2;

# Seconds of a clock that runs on when the node's time is set, so that a jump of it ends no job.
sub seconds {
    return clock_gettime(CLOCK_MONOTONIC);
}

# prctl's option that sends the calling process a signal when its parent dies; a stable value of the Linux ABI.
my $PR_SET_PDEATHSIG = 1;

# Asks for SIGTERM when the parent dies, in a child just before it runs its command; the setting survives exec. A
# parent that died before the request is no longer the parent, and the child ends at once.
sub end_with_parent {
    my ($parent) = @_;

    syscall(PVE::Syscall::prctl, $PR_SET_PDEATHSIG, SIGTERM) == 0 or die "prctl: $!\n";
    POSIX::_exit(1) if getppid() != $parent;
}

# The signals that stop a task. They are held while a child is forked: a handler that dies, as qemu-server's does, must
# run in the task alone, once the caller knows the child, and never in a child that has not run its command yet, which
# would carry on in the task's code.
my @STOP_SIGNALS = qw(TERM INT QUIT HUP);
my $STOP_SET = POSIX::SigSet->new(SIGTERM, SIGINT, SIGQUIT, SIGHUP);

# A pipe that holds one secret, for a child to read from a descriptor it inherits. Returns the read end, which the
# caller closes once the child has started, and its descriptor number. Nothing is added to the secret: mount.cifs
# would take a trailing newline as part of a password.
sub secret_pipe {
    my ($secret) = @_;

    pipe(my $reader, my $writer) or die "cannot create a pipe: $!\n";
    my $flags = fcntl($reader, F_GETFD, 0) // die "cannot read descriptor flags: $!\n";
    fcntl($reader, F_SETFD, $flags & ~FD_CLOEXEC) or die "cannot pass a pipe on: $!\n";
    print {$writer} $secret // '';
    close($writer) or die "cannot write a pipe: $!\n";
    my ($fd) = fileno($reader) =~ m/^(\d+)$/;
    return ($reader, $fd);
}

#
# Starts a command. The job is a hash:
#   cmd    the command and its arguments
#   env    environment variables to add
#   input  what to write to its standard input, which is /dev/null otherwise
#   log    a file for its output; without one, its output and errors come back on pipes
#   own_group  a process group of its own, which a stop of the task does not reach
#   started    called with the child's PID before a stop can interrupt the caller
#
# Returns the child's PID and the read ends of its standard output and standard error.
#
sub spawn {
    my (%job) = @_;

    my ($input_reader, $input_writer, $output_reader, $output_writer, $error_reader, $error_writer);
    if (defined($job{input})) {
        pipe($input_reader, $input_writer) or die "cannot create a pipe: $!\n";
    }
    if (!$job{log}) {
        pipe($output_reader, $output_writer) or die "cannot create a pipe: $!\n";
        pipe($error_reader, $error_writer) or die "cannot create a pipe: $!\n";
    }

    my $parent = $$;
    my $mask = POSIX::SigSet->new();
    POSIX::sigprocmask(SIG_BLOCK, $STOP_SET, $mask) or die "cannot hold signals: $!\n";
    my $pid = fork();
    if (!defined($pid)) {
        my $error = $!;
        POSIX::sigprocmask(SIG_SETMASK, $mask);
        die "cannot fork: $error\n";
    }
    if (!$pid) {
        eval {
            # The command gets the default action of a signal the task handles, as exec would give it anyway.
            for my $name (@STOP_SIGNALS) {
                $SIG{$name} = 'DEFAULT' if defined($SIG{$name}) && $SIG{$name} ne 'IGNORE';
            }
            POSIX::sigprocmask(SIG_SETMASK, $mask) or die "cannot release signals: $!\n";
            end_with_parent($parent);
            POSIX::setpgid(0, 0) or die "setpgid: $!\n" if $job{own_group};
            if ($input_reader) {
                open(STDIN, '<&', $input_reader) or die "stdin: $!\n";
            } else {
                open(STDIN, '<', '/dev/null') or die "stdin: $!\n";
            }
            if ($job{log}) {
                open(STDOUT, '>>', $job{log}) or die "$job{log}: $!\n";
                open(STDERR, '>&', \*STDOUT) or die "stderr: $!\n";
            } else {
                open(STDOUT, '>&', $output_writer) or die "stdout: $!\n";
                open(STDERR, '>&', $error_writer) or die "stderr: $!\n";
            }
            $ENV{$_} = $job{env}->{$_} for keys %{ $job{env} // {} };
            no warnings 'exec';
            exec { $job{cmd}->[0] } @{ $job{cmd} } or die "cannot run $job{cmd}->[0]: $!\n";
        };
        print STDERR $@;
        POSIX::_exit(127);
    }

    my $started = eval {
        $job{started}->($pid) if $job{started};
        if ($input_writer) {
            close($input_reader);
            # The input is a few short lines of secrets, which a pipe holds until the child reads them.
            print {$input_writer} $job{input};
            close($input_writer);
        }
        close($output_writer) if $output_writer;
        close($error_writer) if $error_writer;
        1;
    };
    my $error = $@;
    POSIX::sigprocmask(SIG_SETMASK, $mask);
    die $error if !$started;
    return { pid => $pid, stdout => $output_reader, stderr => $error_reader };
}

sub send_signal {
    my ($signal, @pids) = @_;
    return kill($signal, @pids);
}

#
# Runs jobs, at most $opts{limit} at a time and in their order, and returns when all have ended. Each job is a hash
# that spawn takes, plus:
#   prepare  called just before the job starts; it may add to the job and returns handles to close once it runs
#   progress_timeout  for how many seconds it may print nothing on its standard output, where a tool says how far it
#                     got; without one it may take any time. A job that is silent for longer is ended, with those
#                     seconds as silent, and counts as failed.
#
# Every line a job prints goes to $opts{line}->($job, $stream, $line), $stream being 'stdout' or 'stderr', and its end
# to $opts{done}->($job, $status, $error), with the wait status, or the error that kept it from starting. When done
# returns false, no further job starts, the running ones get SIGTERM and the failed job's label as stopped_by, and
# $opts{skipped}->($job, 'failed', $label) hears of the rest. A job that had ended by then was not stopped: it has no
# stopped_by, and its own end stands.
#
# A job that was sent SIGTERM and has not ended after $STOP_KILL seconds is sent SIGKILL. One that does not end on that
# either is given up after $KILLED_WAIT seconds: it has held set, and SIGKILL as its status.
#
# A stopped task signals its whole process group, the running jobs included. SIGTERM or SIGINT therefore starts no
# further job, tells $opts{skipped}->($job, 'stopped') of those, and waits for the running ones, so that they can
# clean up and their last lines still come through; then it dies with "interrupted by signal". Sending them a second
# signal would kill them at once, so they get one only when they have not ended after $STOP_GRACE seconds.
#
# $opts{stop}, when given, is asked between reads whether to stop without a signal; it returns the reason, which
# run_jobs dies with once the jobs have ended. The running jobs get SIGTERM at once, since nothing else signalled them.
# Either way, every job that was still running at the stop has stopped set.
#
sub run_jobs {
    my ($jobs, %opts) = @_;

    my $limit = $opts{limit} // 1;
    my @queue = @$jobs;
    my %running;
    my $select = IO::Select->new();
    my $stopping = 0;

    my ($interrupted, $signalled, $requested);
    local $SIG{TERM} = sub { $interrupted //= seconds() };
    local $SIG{INT} = $SIG{TERM};

    # Whether a started job has ended, taking its status when it has.
    my $ended = sub {
        my ($job) = @_;
        return 1 if defined($job->{status});
        return 0 if waitpid($job->{pid}, WNOHANG) != $job->{pid};
        $job->{status} = $?;
        $job->{ended} = seconds();
        return 1;
    };

    # Sends jobs SIGTERM. The first one starts the time after which they are killed.
    my $end = sub {
        my (@ending) = @_;
        $_->{ending} //= seconds() for @ending;
        send_signal('TERM', map { $_->{pid} } @ending);
    };

    my $finish = sub {
        my ($job, $status, $error) = @_;
        my $continue = $opts{done}->($job, $status, $error);
        return if $continue || $stopping;
        $stopping = 1;
        my @stopped = grep { !$ended->($_) } values %running;
        $_->{stopped_by} = $job->{label} for @stopped;
        # One that is ending already is not signalled again, which would kill it while it cleans up.
        $end->(grep { !$_->{ending} } @stopped);
        $opts{skipped}->($_, 'failed', $job->{label}) for splice(@queue);
    };

    while (@queue || %running) {
        if (!$interrupted && $opts{stop} && defined(my $reason = $opts{stop}->())) {
            $requested = $reason;
            $interrupted = seconds();
            $end->(grep { !$_->{ending} } values %running);
            $signalled = 1;
        }
        if ($interrupted) {
            if (!$stopping) {
                $stopping = 1;
                $_->{stopped} = 1 for values %running;
                $_->{ending} //= $interrupted for values %running;
                $opts{skipped}->($_, 'stopped') for splice(@queue);
            }
            if (!$signalled && seconds() - $interrupted >= $STOP_GRACE) {
                $end->(values %running);
                $signalled = 1;
            }
        }
        for my $job (grep { $_->{ending} && !$_->{killed} } values %running) {
            next if seconds() - $job->{ending} < $STOP_KILL;
            send_signal('KILL', $job->{pid});
            $job->{killed} = seconds();
        }

        while (!$stopping && @queue && keys(%running) < $limit) {
            my $job = shift(@queue);
            my $child = eval {
                my @close = $job->{prepare} ? $job->{prepare}->($job) : ();
                my $started = eval { spawn(%$job) };
                my $error = $@;
                close($_) for @close;
                die $error if $error;
                $started;
            };
            if (!$child) {
                $finish->($job, undef, $@ || "cannot start\n");
                next;
            }
            $job->{pid} = $child->{pid};
            $job->{moved} = seconds();
            $job->{open} = 0;
            for my $stream (qw(stdout stderr)) {
                my $fh = $child->{$stream} or next;
                $job->{handles}->{fileno($fh)} = { fh => $fh, stream => $stream, buffer => '' };
                $job->{open}++;
                $select->add($fh);
            }
            $running{ $child->{pid} } = $job;
        }

        for my $fh ($select->can_read(0.5)) {
            my $fileno = fileno($fh);
            my ($job) = grep { $_->{handles}->{$fileno} } values %running;
            my $handle = $job->{handles}->{$fileno};
            my $read = sysread($fh, my $chunk, 65536);
            if ($read) {
                $job->{moved} = seconds() if $handle->{stream} eq 'stdout';
                $handle->{buffer} .= $chunk;
                while ($handle->{buffer} =~ s/^([^\n]*)\n//) {
                    $opts{line}->($job, $handle->{stream}, $1);
                }
                next;
            }
            $opts{line}->($job, $handle->{stream}, $handle->{buffer}) if length($handle->{buffer});
            $select->remove($fh);
            close($fh);
            delete $job->{handles}->{$fileno};
            $job->{open}--;
        }

        # What the jobs printed has been read by now, also after a time in which this process itself did not run.
        for my $job (grep { $_->{progress_timeout} && !$_->{ending} } values %running) {
            my $silent = seconds() - $job->{moved};
            next if $silent < $job->{progress_timeout} || $ended->($job);
            $job->{silent} = int($silent);
            $end->($job);
        }

        for my $pid (keys %running) {
            my $job = $running{$pid};
            if (!$ended->($job)) {
                next if !$job->{killed} || seconds() - $job->{killed} < $KILLED_WAIT;
                $job->{held} = 1;
                $job->{status} = SIGKILL;
                $job->{ended} = 0;
            }
            # What the job wrote is there to read once it has ended; a child it left behind may hold its output
            # open, which is not waited for long.
            next if $job->{open} > 0 && seconds() - $job->{ended} < $OUTPUT_WAIT;
            for my $handle (values %{ $job->{handles} }) {
                $opts{line}->($job, $handle->{stream}, $handle->{buffer}) if length($handle->{buffer});
                $select->remove($handle->{fh});
                close($handle->{fh});
            }
            delete $running{$pid};
            $finish->($job, $job->{status}, undef);
        }
    }
    die "$requested\n" if defined($requested);
    die "interrupted by signal\n" if $interrupted;
    return;
}

1;
