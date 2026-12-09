#!/usr/bin/perl -T
# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
# Fleecing images an interrupted vzdump left behind: the images of the VM on the fleecing storage that its config
# neither records nor uses are freed, on LVM and in a directory alike. Recorded images, volumes the VM uses, other
# names and other VMs stay. An image that does not go is a warning, and the others still go.

use strict;
use warnings;

use Test::More;

use PVE::BackupProvider::Plugin::Abr::Fleecing qw(free_leftovers);
use PVE::QemuConfig;
use PVE::Storage;

my @logged;
my $log = sub { push @logged, "$_[0]: $_[1]" };

sub reset_storages {
    %PVE::Storage::VOLUMES = @_;
    @PVE::Storage::FREED = ();
    %PVE::Storage::FREE_ERROR = ();
    @logged = ();
}

subtest 'unrecorded images go, what the config refers to stays' => sub {
    reset_storages('local-lvm' => [
        'local-lvm:vm-9002-disk-0',
        'local-lvm:vm-9002-fleece-0',
        'local-lvm:vm-9002-fleece-1',
        'local-lvm:vm-9002-fleece-2',
        'local-lvm:vm-9002-fleece-3',
        'local-lvm:vm-9002-fleece-4',
        'local-lvm:vm-9002-fleece-5',
        'local-lvm:vm-9002-fleece-old',
        'local-lvm:vm-90021-fleece-0',
        'local-lvm:vm-9003-fleece-0',
    ]);
    $PVE::QemuConfig::CONFIGS{9002} = {
        scsi0 => 'local-lvm:vm-9002-disk-0,size=3G',
        scsi1 => 'local-lvm:vm-9002-fleece-2,size=1G',
        unused0 => 'local-lvm:vm-9002-fleece-3',
        snapshots => { before => { scsi1 => 'local-lvm:vm-9002-fleece-4,size=1G' } },
        'special-sections' => { fleecing => { 'fleecing-images' => 'local-lvm:vm-9002-fleece-5' } },
    };

    is_deeply(free_leftovers('local-lvm', 9002, $log), [], 'no warnings');
    is_deeply(\@PVE::Storage::FREED, ['local-lvm:vm-9002-fleece-0', 'local-lvm:vm-9002-fleece-1'],
              'the two images nothing refers to are freed');
    is_deeply(\@logged, [
        'info: removing fleecing image local-lvm:vm-9002-fleece-0, which an interrupted backup left behind',
        'info: removing fleecing image local-lvm:vm-9002-fleece-1, which an interrupted backup left behind',
    ], 'each one is logged');
    is(scalar(@{ $PVE::Storage::VOLUMES{'local-lvm'} }), 8,
       'the disk, the used and recorded images and other names stay');
};

subtest 'images in a directory carry the folder and the format' => sub {
    reset_storages('files' => ['files:9002/vm-9002-disk-0.qcow2', 'files:9002/vm-9002-fleece-0.qcow2',
                               'files:9002/vm-9002-fleece-1.raw']);
    $PVE::QemuConfig::CONFIGS{9002} = { scsi0 => 'files:9002/vm-9002-disk-0.qcow2,size=3G' };

    is_deeply(free_leftovers('files', 9002, $log), [], 'no warnings');
    is_deeply(\@PVE::Storage::FREED, ['files:9002/vm-9002-fleece-0.qcow2', 'files:9002/vm-9002-fleece-1.raw'],
              'both images are freed');
};

subtest 'an image that does not go is a warning' => sub {
    reset_storages('local-lvm' => ['local-lvm:vm-9002-fleece-0', 'local-lvm:vm-9002-fleece-1']);
    $PVE::Storage::FREE_ERROR{'local-lvm:vm-9002-fleece-0'} = "lvremove failed: Logical volume in use\n";
    $PVE::QemuConfig::CONFIGS{9002} = {};

    is_deeply(free_leftovers('local-lvm', 9002, $log),
              ['left-over fleecing image local-lvm:vm-9002-fleece-0 was not removed: lvremove failed: '
               . 'Logical volume in use'], 'the warning says which image and why');
    is_deeply(\@PVE::Storage::FREED, ['local-lvm:vm-9002-fleece-1'], 'the other image still goes');
};

subtest 'nothing to free' => sub {
    reset_storages('local-lvm' => ['local-lvm:vm-9002-disk-0']);
    $PVE::QemuConfig::CONFIGS{9002} = { scsi0 => 'local-lvm:vm-9002-disk-0,size=3G' };

    is_deeply(free_leftovers('local-lvm', 9002, $log), [], 'no warnings');
    is_deeply([@PVE::Storage::FREED, @logged], [], 'nothing freed or logged');
};

done_testing();
