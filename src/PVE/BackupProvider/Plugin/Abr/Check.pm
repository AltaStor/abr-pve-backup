# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)

package PVE::BackupProvider::Plugin::Abr::Check;

# Whether this node reaches the repository of a run. abr-node-helper asks before abr-core changes anything for the run,
# so that a repository the node cannot reach fails it before vzdump freezes the guest and makes its fleecing images,
# and before a restore stops the VM it replaces or creates a new one, with the reason the run itself would give.
#
# abr-nbd-tool's info opens the repository as a backup opens it and writes nothing to it. On S3 it asks for the bucket
# and its Object Lock settings with the run's keys. An SMB share is mounted read-only in a private mount namespace,
# with the account and options of the run, and info opens its top folder.

use strict;
use warnings;

use Exporter qw(import);
use File::Path qw(make_path);
use JSON::PP;
use Time::HiRes qw(time);

use PVE::BackupProvider::Plugin::Abr::Command qw(tool_keys check_command repository_wrapper tool_failure);
use PVE::BackupProvider::Plugin::Abr::Process qw(secret_pipe run_jobs);

our @EXPORT_OK = qw(check_repository);

# How long the check may take. abr-nbd-tool gives up on an S3 endpoint that does not answer after about 16 s, and
# mount.cifs on a server that does not answer after about 20 s. Tests shorten it.
our $TIMEOUT = 90;

#
# Checks the repository of a run file, as RunFile reads it, with the run's secrets. Returns undef when the node
# reaches the repository, and the reason otherwise.
#
sub check_repository {
    my ($repository, $secrets) = @_;

    # A folder of the node itself has nothing to reach, and a backup creates it when it is missing.
    return undef if !$repository->{s3} && !$repository->{smb};

    my $keys = $repository->{s3} ? tool_keys($repository, { secret_key => $secrets->{secret_key} }) : undef;
    my $cmd = check_command($repository, keys => defined($keys));
    my $job = {
        label => 'check',
        cmd => $cmd,
        input => $keys,
        errors => [],
        output => [],
        prepare => sub {
            my ($job) = @_;
            return () if !$repository->{smb};
            make_path($PVE::BackupProvider::Plugin::Abr::Command::MOUNT_POINT);
            my ($reader, $fd) = secret_pipe($secrets->{smb_password});
            ($job->{cmd}, $job->{env}) = repository_wrapper($repository, $fd, 1, @$cmd);
            return ($reader);
        },
    };

    # A check that takes too long is ended at once: nothing of a backup or a restore is there to clean up.
    local $PVE::BackupProvider::Plugin::Abr::Process::STOP_KILL = 5;
    my $deadline = time() + $TIMEOUT;
    my ($status, $error);
    eval {
        run_jobs([$job],
            line => sub {
                my (undef, $stream, $line) = @_;
                push @{ $job->{ $stream eq 'stderr' ? 'errors' : 'output' } }, $line if length($line);
            },
            done => sub { (undef, $status, $error) = @_; return 1 },
            skipped => sub { return },
            stop => sub { time() > $deadline ? "the repository did not answer within $TIMEOUT seconds" : undef },
        );
    };
    if (my $stopped = $@) {
        chomp($stopped);
        return $stopped;
    }

    my $tool = eval { JSON::PP->new->decode(join("\n", @{ $job->{output} })) };
    return undef if !defined($error) && defined($status) && $status == 0 && ref($tool) eq 'HASH'
        && ($tool->{status} // '') eq 'ok';
    return tool_failure($repository, $status, $job->{errors}, $tool, $error);
}

1;
