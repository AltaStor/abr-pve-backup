# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)

package PVE::BackupProvider::Plugin::Abr::NbdDevice;

# Kernel NBD devices for restores. qemu-server takes only a file or a block device as the source of a restored disk,
# so each nbdkit export is attached read-only to a free /dev/nbdN, which PVE's qemu-img then reads.
#
# Each device a restore attaches has a record in /run/abr/nbd, written before nbd-client runs and removed once the
# device is detached. A task killed outright never detaches its devices; the record names the task, the run and the
# nbdkit that served the device, so that abr-node-helper can release the device once the task is gone.
#
# A stop of the task sends SIGTERM to nbd-client and to the task itself, and qemu-server dies on it wherever the task
# is. An attach that fails or is interrupted therefore leaves the device as it found it: a device that its own
# nbd-client attached is detached again, and keeps its record when it does not detach.

use strict;
use warnings;

use File::Path qw(make_path);
use IO::Select;
use JSON::PP;
use POSIX qw(WNOHANG);

use PVE::BackupProvider::Plugin::Abr::Process qw(spawn);
use PVE::Tools qw(run_command file_read_firstline lock_file);

# The lock that keeps parallel restores from picking the same device; abr-node-helper takes it too. Tests change it.
our $LOCK_FILE = '/run/abr/nbd-devices.lock';
# Where the records of attached devices go. Tests change it.
our $RECORD_DIR = '/run/abr/nbd';
# Where the kernel shows the nbd module and its devices. Tests point it elsewhere.
our $SYSFS = '/sys';

sub record_file {
    my ($index) = @_;
    return "$RECORD_DIR/nbd$index.json";
}

# Replaces the record by a rename, so that abr-node-helper reads a whole one or none.
sub write_record {
    my ($index, $record) = @_;

    make_path($RECORD_DIR, { mode => 0700 });
    my $file = record_file($index);
    my $temporary = "$file.new-$$";
    my $old_umask = umask(077);
    my $opened = open(my $fh, '>', $temporary);
    umask($old_umask);
    $opened or die "cannot write $temporary: $!\n";
    print {$fh} JSON::PP->new->canonical->encode($record), "\n";
    close($fh) or die "cannot write $temporary: $!\n";
    rename($temporary, $file) or die "cannot replace $file: $!\n";
    return;
}

# The process the kernel names for the device, or undef while the device is free.
sub kernel_pid {
    my ($index) = @_;
    my ($pid) = (file_read_firstline("$SYSFS/block/nbd$index/pid") // '') =~ m/^([0-9]+)$/;
    return defined($pid) ? 0 + $pid : undef;
}

# Detaches the device and removes its record; a device that does not detach keeps it. The caller holds the lock.
sub disconnect {
    my ($index) = @_;

    run_command(['nbd-client', '-d', "/dev/nbd$index"], outfunc => sub {}, errfunc => sub {});
    unlink(record_file($index));
    return;
}

# Runs nbd-client to attach the device of the record. The kernel names the nbd-client process for the device it
# attaches, and the record names it too before a stop can interrupt the attach, so that an interrupted attach leaves a
# record that matches the device. Returns nbd-client's PID, why nbd-client failed, and the error that interrupted the
# attach; nbd-client has ended in any case.
sub run_client {
    my ($index, $record) = @_;

    my ($pid, $reaped, $failure);
    eval {
        my $child = spawn(cmd => ['nbd-client', '-u', $record->{socket}, $record->{device}, '-readonly'],
            started => sub {
                ($pid) = @_;
                $record->{nbd_pid} = $pid;
                write_record($index, $record);
            });
        # nbd-client tells its negotiation on standard output, which is read too: it would die by SIGPIPE otherwise.
        my $select = IO::Select->new($child->{stdout}, $child->{stderr});
        my $errors = '';
        while ($select->count) {
            for my $fh ($select->can_read) {
                my $read = sysread($fh, my $buffer, 4096);
                if (!$read) {
                    $select->remove($fh);
                    close($fh);
                    next;
                }
                $errors .= $buffer if $fh == $child->{stderr};
            }
        }
        my @errors = grep { length } map { s/\s+$//r } split(/\n/, $errors);
        waitpid($pid, 0);
        $reaped = 1;
        $failure = @errors ? $errors[-1] : ($? & 127) ? 'nbd-client was ended by signal ' . ($? & 127)
            : 'nbd-client failed with exit code ' . ($? >> 8) if $?;
    };
    my $error = $@;
    if ($pid && !$reaped && waitpid($pid, WNOHANG) == 0) {
        kill('KILL', $pid);
        waitpid($pid, 0);
    }
    return ($pid, $failure, $error);
}

#
# The first free device, attached to the NBD server on the socket. A device is free while the kernel names no
# process serving it. The owner goes into the device's record:
#   run      the run's name, such as restore-9002-1795467995
#   upid     the UPID of the task that attaches the device
#   pidfile  the pidfile of the nbdkit that listens on the socket
#
sub attach {
    my ($socket, $owner) = @_;

    my $device = lock_file($LOCK_FILE, 30, sub {
        my ($count) = (file_read_firstline("$SYSFS/module/nbd/parameters/nbds_max") // '')
            =~ m/^([0-9]{1,4})$/ or die "the nbd kernel module is not loaded\n";
        for my $index (0 .. $count - 1) {
            next if -e "$SYSFS/block/nbd$index/pid";
            my $device = "/dev/nbd$index";
            my $record = { %{ $owner // {} }, device => $device, socket => $socket, nbd_pid => undef };
            my ($pid, $failure, $interrupted);
            eval {
                write_record($index, $record);
                ($pid, $failure, $interrupted) = run_client($index, $record);
            };
            $interrupted ||= $@;
            my $named = kernel_pid($index);
            if (!defined($failure) && !$interrupted) {
                # nbd-client attaches over netlink and ends, so the process the kernel names is gone at once; it
                # still tells this attachment from a later one of the same device.
                $record->{nbd_pid} = $named;
                write_record($index, $record);
                return $device;
            }
            my $error = $interrupted || "attaching $device failed: $failure\n";
            if (defined($pid) && defined($named) && $named == $pid) {
                # Attached for this task, though nbd-client failed or a stop interrupted the wait.
                eval { disconnect($index) };
                die $error;
            }
            unlink(record_file($index));
            # Another NBD user, which does not take this lock, may claim the device between the check and nbd-client.
            next if defined($named) && !$interrupted;
            die $error;
        }
        die "all $count kernel NBD devices are in use\n";
    });
    die $@ if $@;

    # The device reports its size once the connection is up.
    my ($index) = $device =~ m/(\d+)$/;
    my $up = eval {
        for (1 .. 100) {
            return 1 if (file_read_firstline("$SYSFS/block/nbd$index/size") // 0) > 0;
            select(undef, undef, undef, 0.1);
        }
        return 0;
    };
    my $error = $@;
    return $device if $up;
    detach($device);
    die $error || "$device did not come up\n";
}

# Detaches the device and removes its record; a device that does not detach keeps it.
sub detach {
    my ($device) = @_;

    my ($index) = $device =~ m{^/dev/nbd([0-9]{1,4})$} or die "$device is not a kernel NBD device\n";
    lock_file($LOCK_FILE, 30, sub { disconnect($index) });
    die $@ if $@;
    return;
}

1;
