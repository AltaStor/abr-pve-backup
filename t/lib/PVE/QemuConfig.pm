# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)

package PVE::QemuConfig;

# Test stand-in for qemu-server's VM configs: the parsed config of each VM, which a test sets, its lock, and the
# clean-up of the fleecing images it records, which frees them on the stand-in storage and records again those that
# stay.

use strict;
use warnings;

use PVE::QemuServer::Monitor;
use PVE::Storage;

our %CONFIGS;

sub load_config {
    my ($class, $vmid) = @_;

    return $CONFIGS{$vmid} // die "configuration file '/etc/pve/qemu-server/$vmid.conf' does not exist\n";
}

sub remove_lock {
    my ($class, $vmid, $lock) = @_;

    my $conf = $class->load_config($vmid);
    die "VM $vmid is not locked\n" if !defined($conf->{lock});
    die "VM $vmid is locked ($conf->{lock})\n" if $conf->{lock} ne $lock;
    delete $conf->{lock};
    return;
}

sub cleanup_fleecing_images {
    my ($vmid, $storecfg, $log) = @_;

    my $conf = PVE::QemuConfig->load_config($vmid);
    my $fleecing = $conf->{'special-sections'}->{fleecing} // return;
    my @volids = split(/,/, delete($fleecing->{'fleecing-images'}) // '');
    my @failed;
    for my $volid (@volids) {
        $log->('info', "removing (old) fleecing image '$volid'");
        eval { PVE::Storage::vdisk_free($storecfg, $volid) };
        if (my $error = $@) {
            $log->('warn', "error removing fleecing image '$volid' - $error");
            push @failed, $volid;
        }
    }
    $fleecing->{'fleecing-images'} = join(',', @failed) if @failed;
    return;
}

1;
