#!/usr/bin/perl -T
# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
# What a killed vzdump task leaves on its VM, repaired as vzdump's error path would: the NBD server and the snapshot
# access go from QEMU, the fleecing images are freed, the guest is thawed when the task froze it, a VM started for the
# backup is stopped, and the lock goes last. A VM locked for anything else is left alone, and what stays is reported
# with the command that clears it.

use strict;
use warnings;

use Test::More;

use PVE::BackupProvider::Plugin::Abr::Leftovers qw(clean_backup);
use PVE::QemuConfig;
use PVE::QemuServer;
use PVE::QemuServer::Helpers;
use PVE::QemuServer::Monitor;
use PVE::Storage;

$PVE::BackupProvider::Plugin::Abr::Leftovers::QEMU_RUN_DIR = '/nonexistent';

# A running VM that a killed task left locked, with two recorded fleecing images and one it had not recorded yet.
sub killed_backup {
    my (%answers) = @_;

    %PVE::Storage::VOLUMES = ('local-lvm' => [
        'local-lvm:vm-9002-disk-0', 'local-lvm:vm-9002-fleece-0', 'local-lvm:vm-9002-fleece-1',
        'local-lvm:vm-9002-fleece-2',
    ]);
    @PVE::Storage::FREED = ();
    %PVE::Storage::FREE_ERROR = ();
    $PVE::QemuConfig::CONFIGS{9002} = {
        lock => 'backup',
        scsi0 => 'local-lvm:vm-9002-disk-0,size=3G',
        'special-sections' => { fleecing => {
            'fleecing-images' => 'local-lvm:vm-9002-fleece-0,local-lvm:vm-9002-fleece-1' } },
    };
    %PVE::QemuServer::Helpers::RUNNING = (9002 => 1);
    @PVE::QemuServer::STOPPED = ();
    @PVE::QemuServer::Monitor::CALLS = ();
    %PVE::QemuServer::Monitor::ANSWERS = (
        'nbd-server-stop' => sub { die "VM 9002 qmp command 'nbd-server-stop' failed - NBD server not running\n" },
        'guest-fsfreeze-status' => 'frozen',
        'query-status' => { status => 'running' },
        %answers,
    );
}

sub commands {
    return [map { $_->[0] } @PVE::QemuServer::Monitor::CALLS];
}

sub repair {
    return clean_backup(vmid => 9002, storage => 'abr', fleecing_storage => 'local-lvm', @_);
}

subtest 'killed during the guest freeze' => sub {
    killed_backup();
    my $report = repair(freeze => 1);
    is($report->{lock}, 'backup', 'the VM was locked for the backup');
    is_deeply($report->{left}, [], 'nothing stays');
    is_deeply($report->{done}, [
        'freed the fleecing images local-lvm:vm-9002-fleece-0, local-lvm:vm-9002-fleece-1',
        'freed the fleecing image local-lvm:vm-9002-fleece-2, which no config recorded',
        "thawed the guest's file systems, which the killed task had left frozen",
        'removed the lock backup of VM 9002',
    ], 'what was done, with no snapshot access, which the task had not set up');
    is_deeply(commands(), ['nbd-server-stop', 'backup-access-teardown', 'blockdev-del', 'guest-fsfreeze-status',
                           'guest-fsfreeze-thaw', 'query-status'], 'the QEMU and guest agent commands, in order');
    is_deeply($PVE::QemuServer::Monitor::CALLS[1]->[1], { 'target-id' => 'snapshot-access:abr', timeout => 60,
              success => JSON::PP::false }, 'the teardown of the abr storage\'s snapshot access, as failed');
    is_deeply($PVE::Storage::VOLUMES{'local-lvm'}, ['local-lvm:vm-9002-disk-0'], 'only the disk stays');
    ok(!exists($PVE::QemuConfig::CONFIGS{9002}->{lock}), 'the VM is unlocked');
    is_deeply(\@PVE::QemuServer::STOPPED, [], 'and keeps running');
};

subtest 'killed after the snapshot access was set up' => sub {
    killed_backup('nbd-server-stop' => undef, 'guest-fsfreeze-status' => 'thawed');
    my $report = repair(freeze => 1);
    is($report->{done}->[0], 'removed the snapshot access snapshot-access:abr and its NBD exports from QEMU',
       'the snapshot access went');
    ok(!(grep { m/thaw/ } @{ $report->{done} }), 'a thawed guest is not thawed again');
    ok(!exists($PVE::QemuConfig::CONFIGS{9002}->{lock}), 'the VM is unlocked');
};

subtest 'a guest whose freeze was never asked for is not asked about it' => sub {
    killed_backup();
    repair();
    ok(!(grep { m/^guest-/ } @{ commands() }), 'no guest agent command');
};

subtest 'an agent that is busy with the freeze is asked again' => sub {
    my $asked = 0;
    killed_backup('guest-fsfreeze-status' => sub {
        return ++$asked < 3 ? { error => 'got timeout', 'error-is-timeout' => 1 } : 'frozen';
    });
    local $PVE::BackupProvider::Plugin::Abr::Leftovers::THAW_WAIT = 30;
    my $report = repair(freeze => 1);
    is($asked, 3, 'until it answers');
    ok((grep { m/^thawed/ } @{ $report->{done} }), 'and then thawed');
};

subtest 'an agent that does not answer in time' => sub {
    killed_backup('guest-fsfreeze-status' => { error => 'got timeout', 'error-is-timeout' => 1 });
    local $PVE::BackupProvider::Plugin::Abr::Leftovers::THAW_WAIT = 1;
    my $report = repair(freeze => 1);
    is($report->{left}->[0], "the guest's file systems may stay frozen (the guest agent did not answer within 1 s: got "
       . 'timeout); once the guest agent answers, thaw them with qm guest cmd 9002 fsfreeze-thaw',
       'is reported with the command that thaws the guest');
    ok(!exists($PVE::QemuConfig::CONFIGS{9002}->{lock}), 'the VM is unlocked all the same');
};

subtest 'a thaw that fails' => sub {
    killed_backup('guest-fsfreeze-thaw' => sub { die "Agent error: guest-fsfreeze-thaw failed\n" });
    my $report = repair(freeze => 1);
    is($report->{left}->[0], "the guest's file systems stay frozen: Agent error: guest-fsfreeze-thaw failed; thaw them "
       . 'with qm guest cmd 9002 fsfreeze-thaw', 'is reported');
};

subtest 'a snapshot access that does not go keeps the lock' => sub {
    killed_backup('backup-access-teardown' => sub { die "VM 9002 qmp command failed - got timeout\n" });
    my $report = repair(freeze => 1);
    is($report->{left}->[0], 'QEMU may keep the snapshot access snapshot-access:abr: VM 9002 qmp command failed - got '
       . 'timeout', 'the teardown\'s error');
    like($report->{left}->[-1], qr/^VM 9002 keeps the lock backup while QEMU holds .* with qm unlock 9002$/,
         'the lock stays, with the way to remove it');
    is($PVE::QemuConfig::CONFIGS{9002}->{lock}, 'backup', 'the VM is still locked');
};

subtest 'a fleecing image that is not freed keeps the lock' => sub {
    killed_backup();
    %PVE::Storage::FREE_ERROR = ('local-lvm:vm-9002-fleece-1' => "lvremove: Logical volume in use\n");
    my $report = repair();
    is($report->{left}->[0], 'fleecing images local-lvm:vm-9002-fleece-1 stay (error removing fleecing image '
       . "'local-lvm:vm-9002-fleece-1' - lvremove: Logical volume in use); stop and start the VM, then free them with "
       . 'pvesm free local-lvm:vm-9002-fleece-1', 'the image that stays');
    is($PVE::QemuConfig::CONFIGS{9002}->{'special-sections'}->{fleecing}->{'fleecing-images'},
       'local-lvm:vm-9002-fleece-1', 'and stays recorded for the next backup');
    is($PVE::QemuConfig::CONFIGS{9002}->{lock}, 'backup', 'the VM is still locked');
};

subtest 'a VM that vzdump started for the backup is stopped' => sub {
    killed_backup('query-status' => { status => 'prelaunch' });
    my $report = repair();
    is_deeply(\@PVE::QemuServer::STOPPED, [[9002, 1]], 'skipping the lock, which goes next');
    ok((grep { $_ eq 'stopped VM 9002, which vzdump had started for the backup' } @{ $report->{done} }), 'it says so');
    ok(!exists($PVE::QemuConfig::CONFIGS{9002}->{lock}), 'the VM is unlocked');
};

subtest 'a VM that does not run' => sub {
    killed_backup();
    %PVE::QemuServer::Helpers::RUNNING = ();
    my $report = repair(freeze => 1);
    is_deeply(commands(), [], 'gets no QEMU command');
    is_deeply($report->{done}->[-1], 'removed the lock backup of VM 9002', 'but is unlocked');
    is_deeply($PVE::Storage::VOLUMES{'local-lvm'}, ['local-lvm:vm-9002-disk-0'], 'with its images freed');
};

subtest 'VMs that are not locked for a backup are left alone' => sub {
    killed_backup();
    delete $PVE::QemuConfig::CONFIGS{9002}->{lock};
    is_deeply(repair(freeze => 1), { lock => undef, done => [], left => [] }, 'a VM without a lock');
    $PVE::QemuConfig::CONFIGS{9002}->{lock} = 'migrate';
    is_deeply(repair(freeze => 1), { lock => 'migrate', done => [],
              left => ["VM 9002 is locked migrate, which is not a backup's lock: it stays"] }, 'a VM locked otherwise');
    is_deeply(commands(), [], 'neither gets a command');
    is_deeply(\@PVE::Storage::FREED, [], 'nor loses an image');
};

done_testing();
