# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)

package PVE::Storage::Custom::AbrPlugin;

# The "abr" storage: a backup storage whose restore points live in AltaStor, not on the node. It has no properties of
# its own; each backup and restore gets its repository from the run file abr-core writes for the task.
#
# PVE lists no restore points on it, removes none and prunes none: abr-core keeps the catalog and the retention, and
# starts every restore. The storage only names restore points, as backup/<vmid>/qemu-<ctime>, and hands backups and
# restores to the provider.

use strict;
use warnings;

use base qw(PVE::Storage::Plugin);

# The storage API versions this plugin was tested with.
# Version 17 of PVE 9.3 changes nothing here: the storage names no guest volumes and declares no properties.
my ($OLDEST_API, $NEWEST_API) = (11, 17);

# The node's storage API version when it lies in the tested range, so that PVE loads the plugin without a warning,
# and the newest tested version otherwise. A node too old for that version refuses the plugin.
sub api {
    my $version = PVE::Storage::APIVER();
    return $version >= $OLDEST_API && $version <= $NEWEST_API ? $version : $NEWEST_API;
}

sub type {
    return 'abr';
}

sub plugindata {
    return {
        content => [{ backup => 1, none => 1 }, { backup => 1 }],
        features => { 'backup-provider' => 1 },
        'sensitive-properties' => {},
    };
}

sub properties {
    return {};
}

sub options {
    return {
        content => { optional => 1 },
        disable => { optional => 1 },
        nodes => { optional => 1 },
        'prune-backups' => { optional => 1 },
    };
}

sub parse_volname {
    my ($class, $volname) = @_;

    return ('backup', $1, $2) if $volname =~ m!^backup/(([1-9][0-9]{2,8})/qemu-[0-9]{1,12})$!;
    die "unable to parse AltaStor volume name '$volname'\n";
}

# Nothing of a restore point is on the node; restores read it through the provider.
sub path {
    my ($class, $scfg, $volname) = @_;

    $class->parse_volname($volname);
    die "AltaStor restore point '$volname' has no path on the node; restores read it through the provider\n";
}

sub volume_size_info {
    my ($class, $scfg, $storeid, $volname) = @_;

    $class->parse_volname($volname);
    die "AltaStor restore point '$volname' has no size on the node; AltaStor keeps its disk sizes\n";
}

# Always active, with no usage to report: the repository is reached per task.
sub status {
    return (0, 0, 0, 1);
}

sub activate_storage {
    return 1;
}

sub deactivate_storage {
    return 1;
}

sub check_connection {
    return 1;
}

sub activate_volume {
    my ($class, $storeid, $scfg, $volname, $snapname) = @_;

    die "AltaStor restore points have no snapshots\n" if $snapname;
    return 1;
}

sub deactivate_volume {
    return 1;
}

# abr-core keeps the restore points, so PVE sees none.
sub list_volumes {
    return [];
}

sub list_images {
    return [];
}

sub free_image {
    my ($class, $storeid, $scfg, $volname) = @_;

    die "AltaStor restore points are removed by AltaStor, not by PVE\n";
}

sub prune_backups {
    my ($class, $scfg, $storeid, $keep, $vmid, $type, $dryrun, $logfunc) = @_;

    $logfunc->('info', 'retention of AltaStor restore points is managed by AltaStor; nothing pruned') if $logfunc;
    return [];
}

sub get_volume_attribute {
    return undef;
}

sub update_volume_attribute {
    die "AltaStor restore points have no notes or protection in PVE; AltaStor keeps them\n";
}

sub create_base {
    die "the AltaStor storage holds no images\n";
}

sub clone_image {
    die "the AltaStor storage holds no images\n";
}

sub alloc_image {
    die "the AltaStor storage holds no images\n";
}

sub volume_resize {
    die "the AltaStor storage holds no images\n";
}

sub volume_snapshot {
    die "AltaStor restore points have no snapshots\n";
}

sub volume_snapshot_rollback {
    die "AltaStor restore points have no snapshots\n";
}

sub volume_snapshot_delete {
    die "AltaStor restore points have no snapshots\n";
}

sub volume_has_feature {
    return 0;
}

# Loaded here rather than with the storage plugin, so that a problem in the provider fails the backup or restore that
# needs it and not every PVE command that reads the storage configuration.
sub new_backup_provider {
    my ($class, $scfg, $storeid, $log_function) = @_;

    require PVE::BackupProvider::Plugin::Abr;
    return PVE::BackupProvider::Plugin::Abr->new($class, $scfg, $storeid, $log_function);
}

1;
