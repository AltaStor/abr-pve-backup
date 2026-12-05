# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)

package PVE::BackupProvider::Plugin::Abr::NbdDevice;

# Kernel NBD devices for restores. qemu-server takes only a file or a block device as the source of a restored disk,
# so each nbdkit export is attached read-only to a free /dev/nbdN, which PVE's qemu-img then reads.
#
# Each device a restore attaches has a record in /run/abr/nbd, written before nbd-client runs and removed once the
# device is detached. A task killed outright never detaches its devices; the record names the task, the run and the
# nbdkit that served the device, so that abr-node-helper can release the device once the task is gone.

use strict;
use warnings;

use File::Path qw(make_path);
use JSON::PP;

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
            write_record($index, $record);
            my @errors;
            eval {
                run_command(['nbd-client', '-u', $socket, $device, '-readonly'],
                    outfunc => sub {}, errfunc => sub { push @errors, $_[0] });
            };
            if (my $error = $@) {
                unlink(record_file($index));
                # Another NBD user, which does not take this lock, may claim the device between the check and
                # nbd-client.
                next if -e "$SYSFS/block/nbd$index/pid";
                die "attaching $device failed: " . (@errors ? $errors[-1] : $error =~ s/\n$//r) . "\n";
            }
            # nbd-client attaches over netlink and ends, so the process the kernel names is gone at once; it still
            # tells this attachment from a later one of the same device.
            my ($kernel_pid) = (file_read_firstline("$SYSFS/block/nbd$index/pid") // '') =~ m/^([0-9]+)$/;
            $record->{nbd_pid} = defined($kernel_pid) ? 0 + $kernel_pid : undef;
            write_record($index, $record);
            return $device;
        }
        die "all $count kernel NBD devices are in use\n";
    });
    die $@ if $@;

    # The device reports its size once the connection is up.
    my ($index) = $device =~ m/(\d+)$/;
    for (1 .. 100) {
        return $device if (file_read_firstline("$SYSFS/block/nbd$index/size") // 0) > 0;
        select(undef, undef, undef, 0.1);
    }
    detach($device);
    die "$device did not come up\n";
}

# Detaches the device and removes its record; a device that does not detach keeps it.
sub detach {
    my ($device) = @_;

    my ($index) = $device =~ m{^/dev/nbd([0-9]{1,4})$} or die "$device is not a kernel NBD device\n";
    lock_file($LOCK_FILE, 30, sub {
        run_command(['nbd-client', '-d', $device], outfunc => sub {}, errfunc => sub {});
        unlink(record_file($index));
    });
    die $@ if $@;
    return;
}

1;
