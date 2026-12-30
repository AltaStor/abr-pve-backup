#!/usr/bin/perl -T
# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
# The provider, called in the order vzdump and a restore call it, with stand-ins for abr-nbd-tool and nbdkit that
# record what they were given: the result files follow every step, the tools get the settings of the run file and
# their keys on pipes, a failed disk fails the backup, and a chain that does not open fails the restore with nbdkit's
# own reason.

use strict;
use warnings;

use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IO::Socket::UNIX;
use JSON::PP;
use Test::More;

use PVE::BackupProvider::Plugin::Abr;
use PVE::BackupProvider::Plugin::Abr::NbdDevice;
use PVE::QemuConfig;
use PVE::Storage;
use PVE::Storage::Custom::AbrPlugin;

my $BIN = ($FindBin::Bin =~ m/^(.*)$/)[0] . '/bin';
my $dir = (tempdir(CLEANUP => 1) =~ m/^(.*)$/)[0];
$ENV{PATH} = "$BIN:/usr/bin:/bin";
delete @ENV{qw(IFS CDPATH ENV BASH_ENV)};
$ENV{ABR_TEST_DIR} = $dir;

my $RUN = "$dir/run";
make_path($RUN, "$dir/repo");
$PVE::BackupProvider::Plugin::Abr::RUN_DIR = $RUN;
$PVE::BackupProvider::Plugin::Abr::LOG_DIR = "$dir/log";
$PVE::BackupProvider::Plugin::Abr::Command::LIB_DIR = $BIN;
$PVE::BackupProvider::Plugin::Abr::RunFile::OWNER_UID = $<;

my $USER = 'abr@pve!abr-core';
my $KEY = 'the-encryption-key';

# The repository of the runs and their secrets, which a test of another repository changes for itself.
our $REPOSITORY = { mode => 'file', folder => "$dir/repo" };
our $SECRETS = { key => $KEY };

sub task {
    my ($type, $id) = @_;
    return "task UPID:node1:0014A3F2:04B3AF5C:6AFF3AAC:$type:$id:$USER:";
}

sub expires {
    return POSIX::strftime('%Y-%m-%dT%H:%M:%SZ', gmtime(time() + 60));
}

sub write_json {
    my ($file, $data) = @_;
    open(my $fh, '>', $file) or die "cannot write $file: $!";
    print {$fh} encode_json($data);
    close($fh);
    chmod(0600, $file);
}

sub read_json {
    my ($file) = @_;
    open(my $fh, '<', $file) or die "cannot read $file: $!";
    return decode_json(do { local $/; <$fh> });
}

sub read_lines {
    my ($file) = @_;
    open(my $fh, '<', $file) or return [];
    return [map { chomp; $_ } <$fh>];
}

sub backup_run {
    my (%disks) = @_;
    write_json("$RUN/backup-9002.json", {
        format => 'abr-pve-run', version => 1, kind => 'backup', run_id => 'run-1', created => '2026-11-19T10:00:00Z',
        expires => expires(), task_user => $USER, storage => 'abr', vmid => 9002,
        repository => $REPOSITORY,
        options => { compression => 3, parallel_disks => 2 },
        disks => \%disks,
        secrets => $SECRETS,
    });
}

my @logged;
my $provider = PVE::BackupProvider::Plugin::Abr->new('PVE::Storage::Custom::AbrPlugin', {}, 'abr',
    sub { push @logged, "$_[0]: $_[1]" });

my %volumes = (
    'drive-efidisk0' => { 'nbd-path' => "$dir/nbd.sock", 'bitmap-mode' => 'reuse',
                          'bitmap-name' => 'snapshot-access:abr' },
    'drive-scsi0' => { 'nbd-path' => "$dir/nbd.sock", 'bitmap-mode' => 'new', 'bitmap-name' => 'snapshot-access:abr' },
    'drive-tpmstate0-backup' => { 'nbd-path' => "$dir/nbd.sock", 'bitmap-mode' => 'new',
                                  'bitmap-name' => 'snapshot-access:abr' },
);
my %sizes = ('drive-efidisk0' => { size => 540672 }, 'drive-scsi0' => { size => 10737418240 },
             'drive-tpmstate0-backup' => { size => 4194304 });

subtest 'a backup of three disks' => sub {
    local $0 = task('vzdump', 9002);
    backup_run(
        'drive-efidisk0' => { name => 'vm9002-efidisk0', bitmap => 'use', size => 540672 },
        'drive-scsi0' => { name => 'vm9002-scsi0', bitmap => 'use', size => 5368709120 },
        'drive-tpmstate0-backup' => { name => 'vm9002-tpmstate0', bitmap => 'new' },
    );

    is($provider->backup_get_mechanism(9002, 'qemu'), 'nbd', 'NBD exports');
    is_deeply($provider->backup_init(9002, 'qemu', 1795467995), { 'archive-name' => '9002/qemu-1795467995' },
              'the archive name');
    is(read_json("$RUN/backup-9002.result.json")->{status}, 'running', 'the result file says running');

    my $modes = $provider->backup_vm_query_incremental(9002, \%sizes);
    is_deeply($modes, { 'drive-efidisk0' => 'use', 'drive-scsi0' => 'new', 'drive-tpmstate0-backup' => 'new' },
              'the bitmap modes, with a new one for the disk whose size changed');

    $provider->backup_vm(9002, "bios: ovmf\n", \%volumes, { 'firewall-config' => undef });
    my $result = read_json("$RUN/backup-9002.result.json");
    is($result->{guest_config}, "bios: ovmf\n", 'the guest config');
    like($result->{warnings}->[0], qr/drive-scsi0 is 10737418240 bytes, the run file expected 5368709120/,
         'a warning about the size');
    is($result->{disks}->{$_}->{status}, 'ok', "$_ ok") for sort keys %volumes;
    is($result->{disks}->{'drive-efidisk0'}->{kind}, 'incremental', 'the reused bitmap gives an incremental');
    is($result->{disks}->{'drive-scsi0'}->{kind}, 'full', 'a new bitmap a full');
    is($result->{disks}->{'drive-scsi0'}->{tool}->{name}, 'vm9002-scsi0', 'the tool\'s result is kept');

    my $args = read_lines("$dir/args-vm9002-efidisk0");
    my $line = join(' ', @$args);
    like($line, qr/--type incremental --change-id snapshot-access:abr/, 'the incremental reads the bitmap');
    like($line, qr/--nbd \Q$dir\E\/nbd.sock --export drive-efidisk0 --discard/, 'export and discard');
    like($line, qr/--mode file --folder \Q$dir\E\/repo --create-folder --name vm9002-efidisk0 -c 3/, 'repository');
    unlike($line, qr/\Q$KEY\E/, 'the key is not on the command line');
    is_deeply(read_lines("$dir/keys-vm9002-efidisk0"), ['key'], 'but on standard input');
    unlike(join(' ', @{ read_lines("$dir/args-vm9002-scsi0") }), qr/--type/, 'the full has no type');

    ok((grep { $_ eq 'info: drive-scsi0: Data to read: 1048576 bytes in 1 range(s)' } @logged),
        'the amount of data to read goes to the task log');
    ok((grep { $_ eq 'info: drive-scsi0: 50%' } @logged), 'progress goes to the task log');
    ok(!(grep { $_ eq 'info: drive-scsi0: 5%' } @logged), 'every ten percent');

    my $cleanup = $provider->backup_cleanup(9002, 'qemu', 1, {});
    is_deeply($cleanup, { stats => { 'archive-size' => 3 * 4096 } }, 'the stored size');
    $result = read_json("$RUN/backup-9002.result.json");
    is($result->{status}, 'ok', 'the result file says ok');
    ok($result->{finished}, 'with the end time');
    ok(!-e "$RUN/backup-9002.json", 'the run file is gone');
};

subtest 'a disk that fails' => sub {
    local $0 = task('vzdump', 9002);
    backup_run(
        'drive-efidisk0' => { name => 'vm9002-efidisk0', bitmap => 'use' },
        'drive-scsi0' => { name => 'vm9002-scsi0-fail', bitmap => 'use' },
        'drive-tpmstate0-backup' => { name => 'vm9002-tpmstate0', bitmap => 'new' },
    );
    my $data = read_json("$RUN/backup-9002.json");
    $data->{options}->{parallel_disks} = 1;
    write_json("$RUN/backup-9002.json", $data);
    @logged = ();

    $provider->backup_init(9002, 'qemu', 1795467996);
    $provider->backup_vm_query_incremental(9002, \%sizes);
    eval { $provider->backup_vm(9002, "bios: ovmf\n", \%volumes, {}) };
    is($@, "backup of drive-scsi0 failed: the NBD export offers no dirty bitmap 'x'\n",
       'the backup fails with the tool\'s reason, and names only the disk that failed');
    my $disks = read_json("$RUN/backup-9002.result.json")->{disks};
    is($disks->{'drive-efidisk0'}->{status}, 'ok', 'the disk before it was backed up');
    is($disks->{'drive-scsi0'}->{error}, "the NBD export offers no dirty bitmap 'x'", 'the failed disk');
    is($disks->{'drive-scsi0'}->{stopped_by}, undef, 'which failed itself');
    is($disks->{'drive-tpmstate0-backup'}->{error}, 'not started, since drive-scsi0 failed', 'the disk after it');
    is($disks->{'drive-tpmstate0-backup'}->{stopped_by}, 'drive-scsi0', 'which names the disk that failed');
    ok((grep { $_ eq 'warn: drive-tpmstate0-backup: not started, since drive-scsi0 failed' } @logged),
       'and is a warning in the task log');

    $provider->backup_cleanup(9002, 'qemu', 0, { error => "backup failed\n" });
    is(read_json("$RUN/backup-9002.result.json")->{status}, 'error', 'the result file says error');
};

subtest 'a disk that fails stops the others, which say so' => sub {
    local $0 = task('vzdump', 9002);
    backup_run(
        'drive-efidisk0' => { name => 'vm9002-efidisk0-slow', bitmap => 'use' },
        'drive-scsi0' => { name => 'vm9002-scsi0-fail', bitmap => 'use' },
        'drive-tpmstate0-backup' => { name => 'vm9002-tpmstate0', bitmap => 'new' },
    );
    my $data = read_json("$RUN/backup-9002.json");
    $data->{options}->{parallel_disks} = 2;
    write_json("$RUN/backup-9002.json", $data);
    @logged = ();

    $provider->backup_init(9002, 'qemu', 1795467996);
    $provider->backup_vm_query_incremental(9002, \%sizes);
    eval { $provider->backup_vm(9002, "bios: ovmf\n", \%volumes, {}) };
    is($@, "backup of drive-scsi0 failed: the NBD export offers no dirty bitmap 'x'\n",
       'the backup names the disk that failed and its reason, not the disks stopped because of it');
    my $disks = read_json("$RUN/backup-9002.result.json")->{disks};
    is($disks->{'drive-efidisk0'}->{error}, 'stopped, since drive-scsi0 failed', 'the disk running beside it');
    is($disks->{'drive-tpmstate0-backup'}->{error}, 'not started, since drive-scsi0 failed', 'the disk after it');
    is($disks->{$_}->{stopped_by}, 'drive-scsi0', "$_ names the disk that failed")
        for qw(drive-efidisk0 drive-tpmstate0-backup);
    ok((grep { $_ eq 'warn: drive-efidisk0: stopped, since drive-scsi0 failed' } @logged), 'a warning in the task log');
    ok(!(grep { m/exit code/ } @logged), 'with no exit code taken for a cause');

    $provider->backup_cleanup(9002, 'qemu', 0, { error => "backup failed\n" });
};

subtest 'a disk whose tool hangs is stopped, and says how far it got' => sub {
    local $0 = task('vzdump', 9002);
    backup_run(
        'drive-efidisk0' => { name => 'vm9002-efidisk0-slow', bitmap => 'use' },
        'drive-scsi0' => { name => 'vm9002-scsi0-hangs', bitmap => 'use', progress_timeout => 1 },
        'drive-tpmstate0-backup' => { name => 'vm9002-tpmstate0', bitmap => 'new', progress_timeout => 900 },
    );
    @logged = ();

    $provider->backup_init(9002, 'qemu', 1795467996);
    $provider->backup_vm_query_incremental(9002, \%sizes);
    eval { $provider->backup_vm(9002, "bios: ovmf\n", \%volumes, {}) };
    my $silent = "abr-nbd-tool made no progress for 1 seconds with the disk 28% done, so it was stopped: check "
        . "$dir/repo, the network to it, and the storage of the VM's disk";
    is($@, "backup of drive-scsi0 failed: $silent\n", 'the backup fails with how far the disk got');
    my $disks = read_json("$RUN/backup-9002.result.json")->{disks};
    is($disks->{'drive-scsi0'}->{error}, $silent, 'as the result file says');
    is($disks->{'drive-scsi0'}->{stopped_by}, undef, 'of the disk that failed itself');
    is($disks->{'drive-efidisk0'}->{error}, 'stopped, since drive-scsi0 failed', 'a disk without a limit went on until then');
    is($disks->{'drive-tpmstate0-backup'}->{error}, 'not started, since drive-scsi0 failed', 'and the last never started');
    ok((grep { $_ eq "err: drive-scsi0: $silent" } @logged), 'the task log has the reason');

    $provider->backup_cleanup(9002, 'qemu', 0, { error => "backup failed\n" });
};

subtest 'a disk whose repository does not answer says why' => sub {
    local $0 = task('vzdump', 9002);
    backup_run('drive-scsi0' => { name => 'vm9002-scsi0-unreachable', bitmap => 'use' });

    $provider->backup_init(9002, 'qemu', 1795467997);
    $provider->backup_vm_query_incremental(9002, { 'drive-scsi0' => $sizes{'drive-scsi0'} });
    eval { $provider->backup_vm(9002, "bios: ovmf\n", { 'drive-scsi0' => $volumes{'drive-scsi0'} }, {}) };
    is(read_json("$RUN/backup-9002.result.json")->{disks}->{'drive-scsi0'}->{error},
       "S3 bucket 'b' is not accessible at endpoint http://s3.example.com:9000: curlCode: 28, Timeout was reached; "
       . "Failed to initialize backup manager!; failed to initialize 's3' backup storage at 'b'",
       'the cause comes first, then what failed with it');
    $provider->backup_cleanup(9002, 'qemu', 0, { error => "backup failed\n" });
};

subtest 'a tool that is killed says by what' => sub {
    local $0 = task('vzdump', 9002);
    backup_run('drive-scsi0' => { name => 'vm9002-scsi0-killed', bitmap => 'use' });

    $provider->backup_init(9002, 'qemu', 1795467997);
    $provider->backup_vm_query_incremental(9002, { 'drive-scsi0' => $sizes{'drive-scsi0'} });
    eval { $provider->backup_vm(9002, "bios: ovmf\n", { 'drive-scsi0' => $volumes{'drive-scsi0'} }, {}) };
    is(read_json("$RUN/backup-9002.result.json")->{disks}->{'drive-scsi0'}->{error},
       'abr-nbd-tool was ended by SIGKILL', 'the signal, not an exit code 0');
    $provider->backup_cleanup(9002, 'qemu', 0, { error => "backup failed\n" });
};

subtest 'fleecing images an interrupted backup left behind' => sub {
    local $0 = task('vzdump', 9002);
    %PVE::Storage::VOLUMES = ('local-lvm' => ['local-lvm:vm-9002-fleece-0', 'local-lvm:vm-9002-fleece-1']);
    @PVE::Storage::FREED = ();
    %PVE::Storage::FREE_ERROR = ('local-lvm:vm-9002-fleece-1' => "lvremove failed\n");
    $PVE::QemuConfig::CONFIGS{9002} = {};
    my $fleecing_run = sub {
        my ($storage) = @_;
        backup_run('drive-scsi0' => { name => 'vm9002-scsi0', bitmap => 'use' });
        my $data = read_json("$RUN/backup-9002.json");
        $data->{options}->{fleecing_storage} = $storage if defined($storage);
        write_json("$RUN/backup-9002.json", $data);
    };

    $fleecing_run->(undef);
    $provider->backup_init(9002, 'qemu', 1795467998);
    is_deeply(\@PVE::Storage::FREED, [], 'a run file without a fleecing storage frees nothing');
    $provider->backup_cleanup(9002, 'qemu', 0, { error => "stopped\n" });

    @logged = ();
    $fleecing_run->('local-lvm');
    $provider->backup_init(9002, 'qemu', 1795467998);
    is_deeply(\@PVE::Storage::FREED, ['local-lvm:vm-9002-fleece-0'], 'the image is freed before vzdump allocates');
    ok((grep { m/^info: removing fleecing image local-lvm:vm-9002-fleece-0/ } @logged), 'the task log says so');
    my $warning = 'left-over fleecing image local-lvm:vm-9002-fleece-1 was not removed: lvremove failed';
    ok((grep { $_ eq "warn: $warning" } @logged), 'an image that stays is a warning in the task log');
    is_deeply(read_json("$RUN/backup-9002.result.json")->{warnings}, [$warning], 'and in the result');
    $provider->backup_cleanup(9002, 'qemu', 0, { error => "stopped\n" });

    delete $PVE::QemuConfig::CONFIGS{9002};
    $fleecing_run->('local-lvm');
    is_deeply($provider->backup_init(9002, 'qemu', 1795467999), { 'archive-name' => '9002/qemu-1795467999' },
              'a failed look for images does not stop the backup');
    like(read_json("$RUN/backup-9002.result.json")->{warnings}->[0],
         qr/^left-over fleecing images on local-lvm were not looked for: configuration file .* does not exist/,
         'it is a warning');
    $provider->backup_cleanup(9002, 'qemu', 0, { error => "stopped\n" });
};

subtest 'a stop from AltaStor' => sub {
    local $0 = task('vzdump', 9002);
    # The stop file the node helper writes for abr-core: the ID of the run to stop.
    my $stop = sub {
        open(my $fh, '>', "$RUN/backup-9002.stop") or die "cannot write the stop file: $!";
        print {$fh} "$_[0]\n";
        close($fh);
    };

    backup_run('drive-scsi0' => { name => 'vm9002-scsi0', bitmap => 'use' });
    $stop->('run-0');
    is_deeply($provider->backup_init(9002, 'qemu', 1795468000), { 'archive-name' => '9002/qemu-1795468000' },
              'a stop file of an earlier run stops nothing');
    $provider->backup_cleanup(9002, 'qemu', 0, { error => "stopped\n" });

    backup_run('drive-scsi0' => { name => 'vm9002-scsi0', bitmap => 'use' });
    $stop->('run-1');
    eval { $provider->backup_init(9002, 'qemu', 1795468000) };
    is($@, "the backup was stopped from AltaStor\n", 'a stop before the backup starts fails backup_init');
    $provider->backup_cleanup(9002, 'qemu', 0, { error => $@ });
    my $result = read_json("$RUN/backup-9002.result.json");
    is_deeply([$result->{status}, $result->{error}], ['error', 'the backup was stopped from AltaStor'],
              'which the result says');
    unlink("$RUN/backup-9002.stop");

    backup_run('drive-scsi0' => { name => 'vm9002-scsi0', bitmap => 'use' });
    $provider->backup_init(9002, 'qemu', 1795468001);
    $stop->('run-1');
    eval { $provider->backup_vm_query_incremental(9002, { 'drive-scsi0' => $sizes{'drive-scsi0'} }) };
    is($@, "the backup was stopped from AltaStor\n", 'a stop before the bitmap query fails it');
    eval { $provider->backup_vm(9002, "bios: ovmf\n", { 'drive-scsi0' => $volumes{'drive-scsi0'} }, {}) };
    is($@, "the backup was stopped from AltaStor\n", 'a stop during the guest freeze fails backup_vm');
    $provider->backup_cleanup(9002, 'qemu', 0, { error => $@ });
    unlink("$RUN/backup-9002.stop");

    backup_run('drive-scsi0' => { name => 'vm9002-scsi0-slow', bitmap => 'use' });
    $provider->backup_init(9002, 'qemu', 1795468002);
    $provider->backup_vm_query_incremental(9002, { 'drive-scsi0' => $sizes{'drive-scsi0'} });
    my $writer = fork() // die "fork: $!";
    if (!$writer) {
        sleep(1);
        $stop->('run-1');
        POSIX::_exit(0);
    }
    my $start = time();
    eval { $provider->backup_vm(9002, "bios: ovmf\n", { 'drive-scsi0' => $volumes{'drive-scsi0'} }, {}) };
    waitpid($writer, 0);
    is($@, "the backup was stopped from AltaStor\n", 'a stop while the tool runs fails backup_vm');
    ok(time() - $start < 10, 'which stops the tool rather than waiting for it');
    is(read_json("$RUN/backup-9002.result.json")->{disks}->{'drive-scsi0'}->{error},
       'stopped, since the backup was stopped', 'the disk says why it stopped');
    $provider->backup_cleanup(9002, 'qemu', 0, { error => $@ });
    unlink("$RUN/backup-9002.stop");
};

subtest 'backups AltaStor did not start' => sub {
    local $0 = task('vzdump', 9003);
    eval { $provider->backup_init(9003, 'qemu', 1795467995) };
    like($@, qr/no run file for VM 9003: start backups of this storage from AltaStor/, 'no run file');

    backup_run('drive-scsi0' => { name => 'vm9002-scsi0', bitmap => 'use' });
    local $0 = task('vzdump', '');
    eval { $provider->backup_init(9002, 'qemu', 1795467995) };
    like($@, qr/this task backs up '', but AltaStor starts one task per VM/, 'a task for all VMs');
    eval { $provider->backup_init(9002, 'lxc', 1795467995) };
    like($@, qr/VMs only/, 'a container');
};

sub restore_run {
    my (%disks) = @_;
    write_json("$RUN/restore-9002-1795467995.json", {
        format => 'abr-pve-run', version => 1, kind => 'restore', run_id => 'run-2', created => '2026-11-19T10:00:00Z',
        expires => expires(), task_user => $USER, storage => 'abr', archive => 'backup/9002/qemu-1795467995',
        target_vmid => 9010, guest_config => "bios: ovmf\nscsi0: x\n", firewall_config => undef,
        repository => $REPOSITORY,
        disks => \%disks,
        secrets => $SECRETS,
    });
}

my $volname = 'backup/9002/qemu-1795467995';
my (@attached, @owners, @detached);
{
    no warnings 'redefine';
    # nbd-client connects to the socket, which fails once nbdkit has stopped listening.
    *PVE::BackupProvider::Plugin::Abr::NbdDevice::attach = sub {
        my ($socket, $owner) = @_;
        IO::Socket::UNIX->new(Type => SOCK_STREAM(), Peer => $socket) or die "nbd-client: cannot connect to $socket\n";
        push @attached, $socket;
        push @owners, $owner;
        return '/dev/nbd7';
    };
    *PVE::BackupProvider::Plugin::Abr::NbdDevice::detach = sub { push @detached, $_[0] };
}

subtest 'a restore of two disks' => sub {
    local $0 = task('qmrestore', 9010);
    restore_run('drive-efidisk0' => { size => 540672, chain => ['vm9002-efidisk0-full', 'vm9002-efidisk0-inc'] },
                'drive-scsi0' => { size => 5368709120, chain => ['vm9002-scsi0-full'] });

    # qemu-server checks the guest config through a provider object of its own before the restore.
    @logged = ();
    my $checker = PVE::BackupProvider::Plugin::Abr->new('PVE::Storage::Custom::AbrPlugin', {}, 'abr',
        sub { push @logged, "$_[0]: $_[1]" });
    is($checker->archive_get_guest_config($volname), "bios: ovmf\nscsi0: x\n", 'the guest config, to check it');
    is($provider->archive_get_guest_config($volname), "bios: ovmf\nscsi0: x\n", 'the guest config');
    is(scalar(grep { m/^info: run \S+: restore of / } @logged), 1, 'the task log names the run once');
    is($provider->archive_get_firewall_config($volname), undef, 'no firewall config');
    is_deeply($provider->restore_vm_init($volname), { 'drive-efidisk0' => { size => 540672 },
                                                      'drive-scsi0' => { size => 5368709120 } }, 'the disk sizes');

    is_deeply($provider->restore_vm_volume_init($volname, 'drive-efidisk0', {}), { 'qemu-img-path' => '/dev/nbd7' },
              'the disk is served on an NBD device');
    my $args = read_lines("$dir/nbdkit-args-vm9002-efidisk0-full,vm9002-efidisk0-inc");
    my $line = join(' ', @$args);
    like($line, qr/-f -r -U \S+ -P \S+ --exit-with-parent \S+nbdkit-abr-plugin.so folder=\Q$dir\E\/repo /,
         'read-only, in the foreground, with the plugin');
    like($line, qr/chain=vm9002-efidisk0-full,vm9002-efidisk0-inc key=-[0-9]+/, 'the chain, and the key on a pipe');
    unlike(join(' ', @$args[0 .. $#$args - 1]), qr/\Q$KEY\E/, 'the key is not on the command line');
    is($args->[-1], "read key: $KEY", 'nbdkit read it from the descriptor');
    my $result = read_json("$RUN/restore-9002-1795467995.result.json");
    is($result->{disks}->{'drive-efidisk0'}->{status}, 'serving', 'serving');
    is($result->{disks}->{'drive-efidisk0'}->{nbd_device}, '/dev/nbd7', 'on the device');
    (my $pidfile = $attached[0]) =~ s/\.sock$/.pid/;
    is_deeply($owners[0], { run => 'restore-9002-1795467995', upid => task('qmrestore', 9010) =~ s/^task //r,
                            pidfile => $pidfile },
              'whose record names the run, the task and nbdkit\'s pidfile');

    $provider->restore_vm_volume_cleanup($volname, 'drive-efidisk0', {});
    is_deeply(\@detached, ['/dev/nbd7'], 'the device is detached');
    ok(!-e $attached[0], 'and nbdkit is stopped');
    is(read_json("$RUN/restore-9002-1795467995.result.json")->{disks}->{'drive-efidisk0'}->{status}, 'released',
       'released');

    $provider->restore_vm_volume_init($volname, 'drive-scsi0', {});
    # PVE skips the cleanup of a disk when its own check fails; the cleanup of the VM releases it.
    $provider->restore_vm_cleanup($volname);
    ok(!-e $attached[1], 'the restore\'s cleanup stops what is left');
    $result = read_json("$RUN/restore-9002-1795467995.result.json");
    is($result->{status}, 'ok', 'the result file says ok');
    ok(!-e "$RUN/restore-9002-1795467995.json", 'the restore file is gone');
};

subtest 'an S3 repository, whose keys are on no command line' => sub {
    local $REPOSITORY = { mode => 's3', folder => 'abr-backups', path => 'pve/9002',
                          s3 => { endpoint => 'http://s3.example.com:9000', access_key => 'ACCESS' } };
    local $SECRETS = { key => $KEY, secret_key => 'the-secret' };
    {
        local $0 = task('vzdump', 9002);
        backup_run('drive-scsi0' => { name => 'vm9002-s3', bitmap => 'new' });
        $provider->backup_init(9002, 'qemu', 1795467995);
        $provider->backup_vm_query_incremental(9002, { 'drive-scsi0' => $sizes{'drive-scsi0'} });
        $provider->backup_vm(9002, "bios: ovmf\n", { 'drive-scsi0' => $volumes{'drive-scsi0'} }, {});
        $provider->backup_cleanup(9002, 'qemu', 1, {});
    }
    my $line = join(' ', @{ read_lines("$dir/args-vm9002-s3") });
    like($line, qr/--mode s3 --folder abr-backups --path pve\/9002 /, 'a backup into the bucket');
    unlike($line, qr/\Q$KEY\E|the-secret|ACCESS/, 'none of its keys on the command line');
    is_deeply(read_lines("$dir/keys-vm9002-s3"), ['key', 'access-key', 'secret-key'], 'but on standard input');

    local $0 = task('qmrestore', 9010);
    restore_run('drive-scsi0' => { size => 5368709120, chain => ['vm9002-s3'] });
    $provider->restore_vm_volume_init($volname, 'drive-scsi0', {});
    my $args = read_lines("$dir/nbdkit-args-vm9002-s3");
    my @read = splice(@$args, -3);
    like(join(' ', @$args), qr/mode=s3 .*access-key=-[0-9]+ secret-key=-[0-9]+ /, 'a restore with its keys on pipes');
    unlike(join(' ', @$args), qr/\Q$KEY\E|the-secret|ACCESS/, 'and none of them on the command line');
    is_deeply(\@read, ['read access-key: ACCESS', 'read secret-key: the-secret', "read key: $KEY"],
              'nbdkit read each from its own');
    $provider->restore_vm_volume_cleanup($volname, 'drive-scsi0', {});
    $provider->restore_vm_cleanup($volname);
};

subtest 'a chain that does not open' => sub {
    local $0 = task('qmrestore', 9010);
    restore_run('drive-scsi0' => { size => 5368709120, chain => ['vm9002-scsi0-full', 'nosuch'] });
    eval { $provider->restore_vm_volume_init($volname, 'drive-scsi0', {}) };
    like($@, qr/^drive-scsi0: Failed to open index file nosuch.abri; failed to open backup 'nosuch'$/,
         'the restore fails with nbdkit\'s reason');
    $provider->restore_vm_cleanup($volname);
    my $result = read_json("$RUN/restore-9002-1795467995.result.json");
    is($result->{status}, 'error', 'the result file says error');
    is($result->{error}, 'serving drive-scsi0 failed', 'and which disk');
};

subtest 'a chain that does not open after nbdkit listens' => sub {
    local $0 = task('qmrestore', 9010);
    restore_run('drive-scsi0' => { size => 5368709120, chain => ['badkey'] });
    eval { $provider->restore_vm_volume_init($volname, 'drive-scsi0', {}) };
    like($@, qr/^drive-scsi0: the key does not decrypt backup 'badkey'$/, 'the restore fails with nbdkit\'s reason');
    is_deeply([glob("$RUN/restore-*-drive-scsi0.*")], [], 'and nbdkit\'s pidfile and socket are gone');
    $provider->restore_vm_cleanup($volname);
};

subtest 'nbdkit that does not end after a disk is killed' => sub {
    local $0 = task('qmrestore', 9010);
    local $PVE::BackupProvider::Plugin::Abr::NBDKIT_STOP_GRACE = 1;
    restore_run('drive-scsi0' => { size => 5368709120, chain => ['stuck'] });
    $provider->restore_vm_volume_init($volname, 'drive-scsi0', {});
    my ($pidfile) = glob("$RUN/restore-*-drive-scsi0.pid");
    my ($pid) = read_lines($pidfile)->[0] =~ m/^([0-9]+)$/;
    my $started = time();
    $provider->restore_vm_volume_cleanup($volname, 'drive-scsi0', {});
    ok(time() - $started <= 3, 'the cleanup waits only the grace time');
    ok(!kill(0, $pid), 'and nbdkit is gone');
    $provider->restore_vm_cleanup($volname);
};

subtest 'restores AltaStor did not start' => sub {
    local $0 = task('qmrestore', 9011);
    restore_run('drive-scsi0' => { size => 5368709120, chain => ['vm9002-scsi0-full'] });
    eval { $provider->archive_get_guest_config($volname) };
    like($@, qr/this task restores to VM '9011', the restore file to VM 9010/, 'another target VM');
    unlink("$RUN/restore-9002-1795467995.json");
    eval { $provider->archive_get_guest_config('backup/9002/qemu-1795467999') };
    like($@, qr/no restore file for backup\/9002\/qemu-1795467999/, 'no restore file');
};

subtest 'a backup server with a storage of its own' => sub {
    local $0 = task('vzdump', 9002);
    my $own = PVE::BackupProvider::Plugin::Abr->new('PVE::Storage::Custom::AbrPlugin', {}, 'abr-inv1', sub { });
    backup_run('drive-scsi0' => { name => 'vm9002-scsi0', bitmap => 'new' });
    my $data = read_json("$RUN/backup-9002.json");
    unlink("$RUN/backup-9002.json");
    eval { $own->backup_init(9002, 'qemu', 1795467995) };
    like($@, qr/no run file for VM 9002/, 'reads no run file of the shared storage');
    $data->{storage} = 'abr-inv1';
    write_json("$RUN/backup-9002-abr-inv1.json", $data);
    is_deeply($own->backup_init(9002, 'qemu', 1795467995), { 'archive-name' => '9002/qemu-1795467995' },
              'but the one that carries its name');
    ok(-e "$RUN/backup-9002-abr-inv1.result.json", 'and writes its result file by that name');
    unlink("$RUN/backup-9002-abr-inv1.json", "$RUN/backup-9002-abr-inv1.result.json");
};

done_testing();
