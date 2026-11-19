# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)

package PVE::BackupProvider::Plugin::Abr::NbdDevice;

# Kernel NBD devices for restores. qemu-server takes only a file or a block device as the source of a restored disk,
# so each nbdkit export is attached read-only to a free /dev/nbdN, which PVE's qemu-img then reads.

use strict;
use warnings;

use PVE::Tools qw(run_command file_read_firstline lock_file);

# The lock that keeps parallel restores from picking the same device. Tests change it.
our $LOCK_FILE = '/run/abr/nbd-devices.lock';

# The first free device, attached to the NBD server on the socket. A device is free while the kernel names no
# process serving it.
sub attach {
    my ($socket) = @_;

    my $device = lock_file($LOCK_FILE, 30, sub {
        my ($count) = (file_read_firstline('/sys/module/nbd/parameters/nbds_max') // '')
            =~ m/^([0-9]{1,4})$/ or die "the nbd kernel module is not loaded\n";
        for my $index (0 .. $count - 1) {
            next if -e "/sys/block/nbd$index/pid";
            my $device = "/dev/nbd$index";
            my @errors;
            eval {
                run_command(['nbd-client', '-u', $socket, $device, '-readonly'],
                    outfunc => sub {}, errfunc => sub { push @errors, $_[0] });
            };
            die "attaching $device failed: " . (@errors ? $errors[-1] : $@ =~ s/\n$//r) . "\n" if $@;
            return $device;
        }
        die "all $count kernel NBD devices are in use\n";
    });
    die $@ if $@;

    # The device reports its size once the connection is up.
    my ($index) = $device =~ m/(\d+)$/;
    for (1 .. 100) {
        return $device if (file_read_firstline("/sys/block/nbd$index/size") // 0) > 0;
        select(undef, undef, undef, 0.1);
    }
    detach($device);
    die "$device did not come up\n";
}

sub detach {
    my ($device) = @_;

    run_command(['nbd-client', '-d', $device], outfunc => sub {}, errfunc => sub {});
    return;
}

1;
