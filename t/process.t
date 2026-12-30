#!/usr/bin/perl -T
# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
# Processes: a secret reaches a child on a pipe exactly as given, input reaches its standard input, jobs run side by
# side up to the limit with every line passed on, a failed job stops the rest, and a child ends when the process that
# started it is killed. A child in a process group of its own outlasts a stop of the task's group, and a stop while
# a child starts reaches the caller only once it knows the child.

use strict;
use warnings;

use Test::More;
use POSIX ();
use Time::HiRes qw(time);

use PVE::BackupProvider::Plugin::Abr::Process qw(secret_pipe spawn run_jobs);

$ENV{PATH} = '/usr/bin:/bin';
delete @ENV{qw(IFS CDPATH ENV BASH_ENV)};

# Runs the jobs and returns what each printed and how it ended, by its label.
sub run {
    my ($jobs, %opts) = @_;

    my %seen;
    run_jobs($jobs,
        limit => $opts{limit},
        line => sub { my ($job, $stream, $line) = @_; push @{ $seen{ $job->{label} }->{$stream} }, $line },
        done => sub {
            my ($job, $status, $error) = @_;
            $seen{ $job->{label} }->{status} = $status;
            $seen{ $job->{label} }->{error} = $error;
            $seen{ $job->{label} }->{ended} = time();
            $seen{ $job->{label} }->{stopped_by} = $job->{stopped_by};
            $seen{ $job->{label} }->{$_} = $job->{$_} for qw(silent held);
            return $opts{done} ? $opts{done}->($job, $status) : 1;
        },
        skipped => sub { $seen{ $_[0]->{label} }->{skipped} = $_[2] // $_[1] },
    );
    return \%seen;
}

sub shell {
    my ($label, $script, %more) = @_;
    return { label => $label, cmd => ['/bin/sh', '-c', $script, 'sh', @{ $more{args} // [] }], %more };
}

subtest 'a secret on a pipe' => sub {
    my $secret = 'pa$$ word "quoted"';
    my $seen = run([shell('secret', 'cat <&"$1"', prepare => sub {
        my ($job) = @_;
        my ($reader, $fd) = secret_pipe($secret);
        push @{ $job->{cmd} }, $fd;
        return ($reader);
    })]);
    is_deeply($seen->{secret}->{stdout}, [$secret], 'read back as given, with no newline added');
    is($seen->{secret}->{status}, 0, 'exit status 0');
};

subtest 'standard input and the two outputs' => sub {
    my $seen = run([shell('keys', 'cat; echo "to stderr" >&2; printf "last line"',
                          input => "key=k\nsecret-key=s\n\n")]);
    is_deeply($seen->{keys}->{stdout}, ['key=k', 'secret-key=s', '', 'last line'],
              'input, and a last line without newline');
    is_deeply($seen->{keys}->{stderr}, ['to stderr'], 'standard error apart');
};

subtest 'environment and exit status' => sub {
    my $seen = run([shell('env', 'echo "$ABR_TEST"; exit 3', env => { ABR_TEST => 'value' })]);
    is_deeply($seen->{env}->{stdout}, ['value'], 'the added variable');
    is($seen->{env}->{status} >> 8, 3, 'exit status 3');
};

subtest 'at most the limit at a time' => sub {
    my @jobs = map { shell("job$_", 'sleep 0.4; echo done') } 1 .. 3;
    my $start = time();
    my $seen = run(\@jobs, limit => 2);
    my $took = time() - $start;
    ok($took >= 0.8, sprintf('two rounds with a limit of 2 (%.2f s)', $took));
    is_deeply($seen->{$_}->{stdout}, ['done'], "$_ ran") for qw(job1 job2 job3);

    $start = time();
    run([map { shell("job$_", 'sleep 0.4') } 1 .. 3], limit => 3);
    ok(time() - $start < 0.8, 'one round with a limit of 3');
};

subtest 'a failed job stops the others' => sub {
    my $start = time();
    my $seen = run([shell('fails', 'echo "Error: broken" >&2; exit 1'), shell('slow', 'sleep 10'),
                    shell('queued', 'echo never')],
                   limit => 2, done => sub { my ($job, $status) = @_; return $status == 0 });
    is($seen->{fails}->{status} >> 8, 1, 'the failed job');
    is($seen->{slow}->{status} & 127, 15, 'the running job got SIGTERM');
    is($seen->{slow}->{stopped_by}, 'fails', 'and knows which job stopped it');
    is($seen->{fails}->{stopped_by}, undef, 'the failed job was not stopped');
    is($seen->{queued}->{skipped}, 'fails', 'the queued job never started, and knows why');
    ok(time() - $start < 5, 'without waiting for the slow job');
};

subtest 'a job without progress is ended, and one that gets on is not' => sub {
    my $hangs = 'trap "echo cleaning up; exit 1" TERM; echo 28%; echo warning >&2; while :; do sleep 0.1; done';
    my $slow = 'for percent in 20 40 60 80 100; do sleep 0.5; echo $percent%; done';
    my $start = time();
    my $seen = run([shell('hangs', $hangs, progress_timeout => 1), shell('slow', $slow, progress_timeout => 1)],
                   limit => 2);
    is($seen->{hangs}->{silent}, 1, 'the hung job was silent for a second');
    is($seen->{hangs}->{status} >> 8, 1, 'and ended on SIGTERM');
    is_deeply($seen->{hangs}->{stdout}, ['28%', 'cleaning up'], 'with time to clean up');
    is($seen->{slow}->{status}, 0, 'the slow one ran to its end, longer than the limit');
    is($seen->{slow}->{silent}, undef, 'and was never silent for so long');
    ok(time() - $start < 5, 'without a wait for more');
};

subtest 'a job without progress that ignores SIGTERM is killed, and stops the others' => sub {
    local $PVE::BackupProvider::Plugin::Abr::Process::STOP_KILL = 1;
    my $seen = run([shell('hangs', 'trap "" TERM; sleep 30', progress_timeout => 1), shell('slow', 'sleep 30'),
                    shell('queued', 'echo never')],
                   limit => 2, done => sub { my ($job, $status) = @_; return $status == 0 });
    is($seen->{hangs}->{status} & 127, 9, 'killed');
    is($seen->{slow}->{stopped_by}, 'hangs', 'the other job was stopped because of it');
    is($seen->{queued}->{skipped}, 'hangs', 'and the queued one never started');
};

subtest 'a job that another one stops and that ignores it is killed too' => sub {
    local $PVE::BackupProvider::Plugin::Abr::Process::STOP_KILL = 1;
    my $start = time();
    my $seen = run([shell('fails', 'sleep 0.3; exit 1'), shell('stuck', 'trap "" TERM; sleep 30')],
                   limit => 2, done => sub { my ($job, $status) = @_; return $status == 0 });
    is($seen->{stuck}->{status} & 127, 9, 'killed');
    is($seen->{stuck}->{stopped_by}, 'fails', 'and it knows which job stopped it');
    ok(time() - $start < 10, 'after the kill time');
};

# No test can hold a process in the kernel, so the signal that would end the job is kept from it.
subtest 'a job that does not even end when it is killed is given up' => sub {
    local $PVE::BackupProvider::Plugin::Abr::Process::STOP_KILL = 0.5;
    local $PVE::BackupProvider::Plugin::Abr::Process::KILLED_WAIT = 0.5;
    my $pid;
    my $seen = do {
        no warnings 'redefine';
        local *PVE::BackupProvider::Plugin::Abr::Process::send_signal = sub { $pid = $_[1] if $_[0] eq 'KILL' };
        run([shell('held', 'echo 1%; exec sleep 30', progress_timeout => 1)]);
    };
    ok($seen->{held}->{held}, 'the job is known to be held');
    is($seen->{held}->{status}, 9, 'with SIGKILL as its status');
    is($seen->{held}->{silent}, 1, 'and the reason it was ended for');
    kill('KILL', $pid) if $pid;
    is(waitpid($pid, 0), $pid, 'while it still ran');
};

# The first job ends by itself while its output stays open, so the second one's failure comes before its end is handled.
subtest 'a job that had failed itself is not taken for a stopped one' => sub {
    my $seen = run([shell('first', 'sleep 10 & exit 3'), shell('second', 'sleep 0.3; exit 1'), shell('slow', 'sleep 10')],
                   limit => 3, done => sub { my ($job, $status) = @_; return $status == 0 });
    is($seen->{second}->{status} >> 8, 1, 'the job whose failure stops the others');
    is($seen->{first}->{status} >> 8, 3, 'the job that failed before it keeps its own status');
    is($seen->{first}->{stopped_by}, undef, 'and was not stopped');
    is($seen->{slow}->{stopped_by}, 'second', 'the job still running was');
};

subtest 'a job that cannot start' => sub {
    my $seen = run([shell('broken', 'true', prepare => sub { die "no pipe today\n" }), shell('next', 'echo ran')]);
    is($seen->{broken}->{status}, undef, 'no exit status');
    is($seen->{broken}->{error}, "no pipe today\n", 'the reason');
    is_deeply($seen->{next}->{stdout}, ['ran'], 'and the next job still runs');

    $seen = run([{ label => 'missing', cmd => ['/nonexistent/abr-nbd-tool'] }]);
    is($seen->{missing}->{status} >> 8, 127, 'a missing program exits with 127');
    like($seen->{missing}->{stderr}->[0], qr/cannot run \/nonexistent\/abr-nbd-tool/, 'and says why');
};

# Runs a job that cleans up on SIGTERM, and a second one behind it, and signals as told once the first is ready.
sub stopped {
    my ($signal, $script) = @_;

    my %seen;
    my $start = time();
    eval {
        my $cleans_up = 'trap "echo cleaning up; exit 1" TERM; echo ready; while :; do sleep 0.1; done';
        run_jobs([shell('tool', $script // $cleans_up),
                  shell('queued', 'echo never')],
            limit => 1,
            line => sub {
                my ($job, $stream, $line) = @_;
                push @{ $seen{lines} }, $line;
                $signal->($job->{pid}) if $line eq 'ready';
            },
            done => sub { $seen{status} = $_[1]; return 1 },
            skipped => sub { $seen{skipped} = "$_[0]->{label} ($_[1])" },
        );
    };
    $seen{error} = $@;
    $seen{took} = time() - $start;
    return \%seen;
}

subtest 'a stop waits for the running job to clean up' => sub {
    # A stopped task signals its whole process group: the job and the provider.
    my $seen = stopped(sub { kill('TERM', $_[0], $$) });
    is($seen->{error}, "interrupted by signal\n", 'it ends as vzdump does on a signal');
    is_deeply($seen->{lines}, ['ready', 'cleaning up'], 'the job cleaned up, and its last line came through');
    is($seen->{status} >> 8, 1, 'the job ended on its own');
    is($seen->{skipped}, 'queued (stopped)', 'the next job never started');
    ok($seen->{took} < $PVE::BackupProvider::Plugin::Abr::Process::STOP_GRACE, 'no second signal was needed');
};

subtest 'a stop the job did not get' => sub {
    local $PVE::BackupProvider::Plugin::Abr::Process::STOP_GRACE = 1;
    my $seen = stopped(sub { kill('TERM', $$) });
    is_deeply($seen->{lines}, ['ready', 'cleaning up'], 'the job is sent the signal after the grace time');
    ok($seen->{took} >= 1, sprintf('not before (%.1f s)', $seen->{took}));
};

subtest 'a job that ignores the stop' => sub {
    local $PVE::BackupProvider::Plugin::Abr::Process::STOP_GRACE = 1;
    local $PVE::BackupProvider::Plugin::Abr::Process::STOP_KILL = 2;
    my $seen = stopped(sub { kill('TERM', $_[0], $$) }, 'trap "" TERM; echo ready; sleep 30');
    is($seen->{status} & 127, 9, 'is killed');
    ok($seen->{took} < 10, sprintf('after the kill time (%.1f s)', $seen->{took}));
};

subtest 'a stop the caller asks for' => sub {
    my ($asked, %seen);
    my $start = time();
    eval {
        run_jobs([shell('tool', 'trap "echo cleaning up; exit 1" TERM; echo ready; while :; do sleep 0.1; done'),
                  shell('queued', 'echo never')],
            limit => 1,
            line => sub { push @{ $seen{lines} }, $_[2]; $asked = 1 if $_[2] eq 'ready' },
            done => sub { $seen{stopped} = $_[0]->{stopped}; return 0 },
            skipped => sub { $seen{skipped} = "$_[0]->{label} ($_[1])" },
            stop => sub { return $asked ? 'the backup was stopped' : undef },
        );
    };
    is($@, "the backup was stopped\n", 'ends with the reason the caller gave');
    is_deeply($seen{lines}, ['ready', 'cleaning up'], 'the job got SIGTERM, which nothing else sent, and cleaned up');
    ok($seen{stopped}, 'it is marked as stopped');
    is($seen{skipped}, 'queued (stopped)', 'the next job never started');
    ok(time() - $start < $PVE::BackupProvider::Plugin::Abr::Process::STOP_GRACE, 'with no wait for a grace time');
};

subtest 'a child ends when the task is killed alone' => sub {
    # A stand-in for the task's process starts a job that would run for a minute, tells its PID, and is killed with
    # SIGKILL, which reaches neither the job nor its process group.
    pipe(my $reader, my $writer) or die "pipe: $!";
    my $task = fork() // die "fork: $!";
    if (!$task) {
        close($reader);
        my $job = spawn(cmd => ['/bin/sh', '-c', 'trap "exit 143" TERM; sleep 60 & wait'], log => '/dev/null');
        print {$writer} "$job->{pid}\n";
        close($writer);
        sleep(60);
        POSIX::_exit(0);
    }
    close($writer);
    my ($child) = (scalar(<$reader>) // '') =~ m/^(\d+)$/;
    ok($child, 'the job started');
    kill('KILL', $task);
    waitpid($task, 0);
    my $deadline = time() + 10;
    while (kill(0, $child) && time() < $deadline) {
        select(undef, undef, undef, 0.1);
    }
    ok(!kill(0, $child), 'the job has ended');
};

# Whether the process runs; a zombie that its parent has not reaped yet has ended.
sub running {
    my ($pid) = @_;
    open(my $fh, '<', "/proc/$pid/stat") or return 0;
    my ($state) = (scalar(<$fh>) // '') =~ m/\)\s+(\S)/;
    return defined($state) && $state ne 'Z';
}

subtest 'a child in a group of its own outlasts a stop of the task and ends with it' => sub {
    # A stand-in for the task's process leads its own process group, as a PVE task does, and starts two jobs: one in
    # that group and one in a group of its own. A stop signals the task's group, then the task's process is killed.
    pipe(my $reader, my $writer) or die "pipe: $!";
    my $task = fork() // die "fork: $!";
    if (!$task) {
        close($reader);
        POSIX::setpgid(0, 0) or POSIX::_exit(1);
        # A handler, as qemu-server's: an ignored signal would stay ignored in the jobs too.
        $SIG{TERM} = sub {};
        my @jobs = map { spawn(cmd => ['/bin/sh', '-c', 'sleep 60 & wait'], log => '/dev/null', own_group => $_) }
            (0, 1);
        print {$writer} join(' ', map { $_->{pid} } @jobs), "\n";
        close($writer);
        sleep(1) for 1 .. 60;
        POSIX::_exit(0);
    }
    close($writer);
    my ($member, $own) = (scalar(<$reader>) // '') =~ m/^(\d+) (\d+)$/;
    ok($member && $own, 'both jobs started');
    is(getpgrp($own), $own, 'the job leads a group of its own');
    kill('TERM', -$task);
    my $deadline = time() + 10;
    select(undef, undef, undef, 0.1) while running($member) && time() < $deadline;
    ok(!running($member), 'the stop ends the job in the task\'s group');
    ok(running($own), 'but not the job in a group of its own');
    kill('KILL', $task);
    waitpid($task, 0);
    $deadline = time() + 10;
    select(undef, undef, undef, 0.1) while running($own) && time() < $deadline;
    ok(!running($own), 'which ends with the task\'s process');
};

subtest 'a stop while a child starts comes through once the caller knows the child' => sub {
    # The task's handler dies, as qemu-server's does. The stop comes while spawn starts the child: the caller must have
    # its PID before the handler runs, and the child must still run its own command.
    my ($pid, $child);
    my $result = eval {
        local $SIG{TERM} = sub { die "interrupted by signal\n" };
        $child = spawn(cmd => ['/bin/sh', '-c', 'exit 7'], log => '/dev/null', started => sub {
            kill('TERM', $$);
            ($pid) = @_;
        });
        1;
    };
    is($@, "interrupted by signal\n", 'the stop interrupts the caller');
    ok(!$result && !$child, 'once spawn is done');
    ok($pid, 'which knew the child by then');
    waitpid($pid, 0) if $pid;
    is($? >> 8, 7, 'and the child ran its command');
};

subtest 'output to a file' => sub {
    my $log = "/tmp/abr-process-test-$$.log";
    my $child = spawn(cmd => ['/bin/sh', '-c', 'echo out; echo err >&2'], log => $log);
    waitpid($child->{pid}, 0);
    open(my $fh, '<', $log) or die;
    is(join('', <$fh>), "out\nerr\n", 'both outputs in the file');
    unlink($log);
};

done_testing();
