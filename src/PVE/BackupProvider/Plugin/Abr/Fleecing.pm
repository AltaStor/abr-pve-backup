# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)

package PVE::BackupProvider::Plugin::Abr::Fleecing;

# Fleecing images that an interrupted vzdump task left on the fleecing storage.
#
# qemu-server allocates the fleecing images of a backup, vm-<vmid>-fleece-<n>, one after another, and records them in
# the VM's config only when all of them exist. The next backup frees the recorded images before it allocates its own.
# An image allocated by a task killed before that record stays on the storage, and its name makes every later backup
# of the VM fail with "lvcreate ... vm-<vmid>-fleece-0 ... already exists". Removing the VM keeps it too, so it blocks
# the next VM that gets the same VMID.
#
# vzdump calls the provider's backup_init with the VM locked for this backup, before it allocates the images of this
# run. An image with the VM's fleecing name that the config neither records nor uses is then a left-over that no task
# holds, and the provider frees it. Recorded images stay for qemu-server's own clean-up, which runs next.

use strict;
use warnings;

use Exporter qw(import);

our @EXPORT_OK = qw(free_leftovers);

# Volumes the VM's config refers to: its disks, unused disks, pending changes and snapshots, and the fleecing images
# qemu-server recorded.
sub config_volumes {
    my ($conf) = @_;

    my %used;
    PVE::QemuServer::foreach_volid($conf, sub { $used{ $_[0] } = 1 });
    my $recorded = $conf->{'special-sections'}->{fleecing}->{'fleecing-images'} // '';
    $used{$_} = 1 for grep { length } split(/[\s,;]+/, $recorded);
    return \%used;
}

# The VM's fleecing images on the storage that its config does not refer to, as volume IDs. Images in a directory
# carry the VM's folder and the format.
sub leftovers {
    my ($storecfg, $storeid, $vmid, $conf) = @_;

    my $used = config_volumes($conf);
    my $listed = PVE::Storage::vdisk_list($storecfg, $storeid, $vmid)->{$storeid} // [];
    my @found;
    for my $volume (@$listed) {
        my ($volid) = ($volume->{volid} // '')
            =~ m/^(\Q$storeid\E:(?:$vmid\/)?vm-$vmid-fleece-[0-9]+(?:\.(?:raw|qcow2|vmdk))?)$/
            or next;
        push @found, $volid if !$used->{$volid};
    }
    return \@found;
}

# Frees the VM's left-over fleecing images on the storage and logs each one. Returns what could not be freed, as
# warnings.
sub free_leftovers {
    my ($storeid, $vmid, $log) = @_;

    require PVE::QemuConfig;
    require PVE::QemuServer;
    require PVE::Storage;

    my $storecfg = PVE::Storage::config();
    my $conf = PVE::QemuConfig->load_config($vmid);
    my @warnings;
    for my $volid (@{ leftovers($storecfg, $storeid, $vmid, $conf) }) {
        $log->('info', "removing fleecing image $volid, which an interrupted backup left behind");
        eval { PVE::Storage::vdisk_free($storecfg, $volid) };
        if (my $err = $@) {
            chomp($err);
            push @warnings, "left-over fleecing image $volid was not removed: $err";
        }
    }
    return \@warnings;
}

1;
