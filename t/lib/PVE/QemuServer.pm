# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)

package PVE::QemuServer;

# Test stand-in for qemu-server's foreach_volid: the volumes of a VM's drives, unused disks and vmstate, in the config
# itself, its pending changes and its snapshots. vm_stop records the VMs it stops.

use strict;
use warnings;

use PVE::QemuServer::Helpers;

my $VOLUME_KEY = qr/^(?:(?:ide|sata|scsi|virtio|efidisk|tpmstate|unused)[0-9]+|vmstate)$/;

sub foreach_volid {
    my ($conf, $func) = @_;

    my %seen;
    for my $section ($conf, $conf->{pending} // {}, values %{ $conf->{snapshots} // {} }) {
        for my $key (grep { m/$VOLUME_KEY/ } keys %$section) {
            my ($volid) = $section->{$key} =~ m/^(?:file=)?([^,]+)/;
            $seen{$volid} = 1 if defined($volid) && $volid ne 'none';
        }
    }
    $func->($_, {}) for sort keys %seen;
    return;
}

our @STOPPED;

sub vm_stop {
    my ($storecfg, $vmid, $skiplock) = @_;

    push @STOPPED, [$vmid, $skiplock];
    PVE::QemuServer::Helpers::vm_running_locally($vmid) or die "VM $vmid not running\n";
    $PVE::QemuServer::Helpers::RUNNING{$vmid} = 0;
    return;
}

1;
