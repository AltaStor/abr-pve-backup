# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)

package PVE::Storage;

# Test stand-in for PVE's storage module: the API version the plugin asks for, and the volumes of each storage, which
# a test sets and changes.

use strict;
use warnings;

our $APIVER = 17;

# Volume IDs by storage, what vdisk_free freed, and the volumes whose freeing fails with the error given.
our %VOLUMES;
our @FREED;
our %FREE_ERROR;

sub APIVER {
    return $APIVER;
}

sub config {
    return { ids => { map { $_ => {} } keys %VOLUMES } };
}

# The volumes of one storage that belong to the VM, as PVE lists them: the owner is the number in the name.
sub vdisk_list {
    my ($cfg, $storeid, $vmid) = @_;

    die "storage '$storeid' does not exist\n" if !$cfg->{ids}->{$storeid};
    my @owned = grep { m/^[^:]+:(?:[0-9]+\/)?(?:vm|base)-\Q$vmid\E-/ } @{ $VOLUMES{$storeid} };
    return { $storeid => [map { { volid => $_, vmid => $vmid } } sort @owned] };
}

sub vdisk_free {
    my ($cfg, $volid) = @_;

    die $FREE_ERROR{$volid} if $FREE_ERROR{$volid};
    my ($storeid) = split(/:/, $volid);
    $VOLUMES{$storeid} = [grep { $_ ne $volid } @{ $VOLUMES{$storeid} }];
    push @FREED, $volid;
    return;
}

1;
