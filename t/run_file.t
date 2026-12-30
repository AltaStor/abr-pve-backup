#!/usr/bin/perl -T
# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
# Run and result files: the examples of formats/ load, every value comes back untainted, and each broken run file is
# refused with a message that names the problem and never a secret.

use strict;
use warnings;

use File::Temp qw(tempdir);
use FindBin;
use JSON::PP;
use POSIX ();
use Scalar::Util qw(tainted);
use Test::More;

use PVE::BackupProvider::Plugin::Abr::RunFile qw(load_run write_result current_task);

my $FORMATS = ($FindBin::Bin =~ m/^(.*)$/)[0] . '/../formats/examples';
my $dir = tempdir(CLEANUP => 1);

# Run files in tests belong to whoever runs them.
$PVE::BackupProvider::Plugin::Abr::RunFile::OWNER_UID = $<;

my $USER = 'abr@pve!abr-core';
my $BACKUP_TASK = "task UPID:node1:0014A3F2:04B3AF5C:6AFF3AAC:vzdump:9002:$USER:";
my $RESTORE_TASK = "task UPID:node1:00243DF4:04B3AF5C:6AFF3AAC:qmrestore:9010:$USER:";

sub example {
    my ($name) = @_;

    open(my $fh, '<', "$FORMATS/$name") or die "cannot read $name: $!";
    my $data = decode_json(do { local $/; <$fh> });
    close($fh);
    # The examples expired long ago; a test run file expires in a minute.
    $data->{expires} = POSIX::strftime('%Y-%m-%dT%H:%M:%SZ', gmtime(time() + 60));
    return $data;
}

# Writes a run file the way abr-core does, with what $change does to the data, and loads it as the given task.
my $count = 0;
sub load {
    my ($data, $kind, %opts) = @_;

    my $file = "$dir/run-" . ++$count . '.json';
    open(my $fh, '>', $file) or die "cannot write $file: $!";
    print {$fh} ref($data) ? encode_json($data) : $data;
    close($fh);
    chmod($opts{mode} // 0600, $file);

    local $0 = $opts{task} // ($kind eq 'backup' ? $BACKUP_TASK : $RESTORE_TASK);
    return load_run($file, $kind, $opts{storage} // 'abr');
}

# Expects the run file to be refused with a message that matches.
sub refused {
    my ($what, $data, $kind, $message, %opts) = @_;

    my $run = eval { load($data, $kind, %opts) };
    like($@, $message, $what) or diag("loaded: " . encode_json($run // {}));
}

sub changed {
    my ($name, $change) = @_;

    my $data = example($name);
    $change->($data);
    return $data;
}

my $backup = 'backup-9002.json';
my $restore = 'restore-9002-1795467995.json';

subtest 'the backup example: SMB repository, options and secrets' => sub {
    my $run = load(example($backup), 'backup');
    is($run->{vmid}, 9002, 'vmid');
    is($run->{run_id}, '6b0f3e1c-2d4a-4c1e-9a57-0e3b8f2c7d11', 'run_id');
    is_deeply($run->{repository}, {
        mode => 'file', folder => 'abr/repo1', path => 'pve/9002',
        smb => { share => '//backup.example.com/share', username => 'backup', domain => 'EXAMPLE', version => '3.1.1',
                 seal => 0 },
    }, 'repository');
    is_deeply($run->{options}, { compression => 3, bwlimit => undef, parallel_disks => 4,
                                 fleecing_storage => 'local-lvm' }, 'options');
    is_deeply($run->{disks}->{'drive-scsi0'}, { name => 'vm9002-scsi0-20261117T210000', bitmap => 'use',
                                                size => 5368709120, progress_timeout => 900 }, 'a disk');
    is($run->{disks}->{'drive-tpmstate0-backup'}->{bitmap}, 'new', 'the TPM state asks for a new bitmap');
    is($run->{secrets}->{smb_password}, '<share password>', 'the share password');
    is($run->{task}->{type}, 'vzdump', 'the task from the process name');
    ok(!tainted($_), "untainted: $_") for ($run->{repository}->{folder}, $run->{repository}->{smb}->{share},
        $run->{disks}->{'drive-scsi0'}->{name}, $run->{secrets}->{key}, $run->{vmid},
        $run->{options}->{fleecing_storage});
};

subtest 'the restore example: S3 repository and chains' => sub {
    my $run = load(example($restore), 'restore');
    is($run->{archive}, 'backup/9002/qemu-1795467995', 'archive');
    is($run->{target_vmid}, 9010, 'target VM');
    is_deeply($run->{repository}, {
        mode => 's3', folder => 'abr-backups', path => 'pve/9002',
        s3 => { endpoint => 'https://s3.example.com:9000', region => 'us-east-1', access_key => 'ABRPVEACCESSKEY',
                path_style => 1, verify_tls => 1, read_threads => 8, read_ahead => 16 },
    }, 'repository');
    is_deeply($run->{disks}->{'drive-efidisk0'}->{chain},
              ['20261116T210000/vm9002-efidisk0', '20261117T210000/vm9002-efidisk0'],
              'a chain across session folders, oldest first');
    is_deeply($run->{disks}->{'drive-scsi0'}->{chain}, ['vm9002-scsi0-20261117T210000'], 'a chain of one backup');
    my $digests = $run->{disks}->{'drive-efidisk0'}->{index_digests};
    is_deeply($digests, [undef, '5f0c9f0c1c1a4d0c8f5ab2a4d3a0b7f6c2e18d9b34f7a6051e2d3c4b5a697887'],
              'the digests of the indexes, where one was recorded');
    ok(!tainted($digests->[1]), 'a digest is untainted');
    is($run->{disks}->{'drive-scsi0'}->{index_digests}, undef, 'a disk without digests');
    like($run->{guest_config}, qr/^bios: ovmf\n/, 'guest config');
    is($run->{firewall_config}, undef, 'no firewall config');
    ok(!tainted($run->{disks}->{'drive-efidisk0'}->{chain}->[1]), 'chain names are untainted');
};

subtest 'a repository on a folder of the node' => sub {
    my $local = sub {
        my ($folder) = @_;
        return changed($backup, sub {
            $_[0]->{repository} = { mode => 'file', folder => $folder };
            delete $_[0]->{secrets}->{smb_password};
        });
    };
    my $run = load($local->('/mnt/abr'), 'backup');
    is_deeply($run->{repository}, { mode => 'file', folder => '/mnt/abr', path => '' }, 'absolute folder, no path');
    refused('a relative folder without SMB', $local->('mnt/abr'), 'backup',
            qr/repository\.folder has an invalid value/);
};

subtest 'immutability' => sub {
    my $s3 = sub {
        my ($immutability) = @_;
        return changed($backup, sub {
            $_[0]->{repository} = { mode => 's3', folder => 'abr-backups', s3 => {} };
            delete $_[0]->{secrets}->{smb_password};
            $_[0]->{options}->{immutability} = $immutability;
        });
    };
    my $run = load($s3->({ mode => 'compliance', retention_days => 30 }), 'backup');
    is_deeply($run->{options}->{immutability}, { mode => 'compliance', retention_days => 30, retention_till => undef },
              'days');
    $run = load($s3->({ mode => 'governance', retention_till => '2027-01-01T00:00:00Z' }), 'backup');
    is($run->{options}->{immutability}->{retention_till}, '2027-01-01T00:00:00Z', 'a date');
    refused('both periods',
            $s3->({ mode => 'governance', retention_days => 1, retention_till => '2027-01-01T00:00:00Z' }), 'backup',
            qr/takes one of retention_days and retention_till/);
    refused('no period', $s3->({ mode => 'governance' }), 'backup', qr/takes one of/);
    refused('a mode S3 does not have', $s3->({ mode => 'legal-hold', retention_days => 1 }), 'backup',
            qr/immutability\.mode has an invalid value/);
    refused('on a file repository', changed($backup, sub {
        $_[0]->{options}->{immutability} = { mode => 'governance', retention_days => 1 } }), 'backup',
        qr/needs an S3 repository/);
};

subtest 'no run file' => sub {
    local $0 = $BACKUP_TASK;
    is(load_run("$dir/missing.json", 'backup', 'abr'), undef, 'undef, for the caller to refuse the task');
};

subtest 'the file itself' => sub {
    refused('readable by its group', example($backup), 'backup', qr/must belong to root and be readable by root only/,
            mode => 0640);
    refused('not JSON', '{"format": ', 'backup', qr/is not valid JSON/);
    refused('another format', changed($backup, sub { $_[0]->{format} = 'abr-pve-result' }), 'backup',
            qr/is not an abr-pve-run file/);
    refused('version 2', changed($backup, sub { $_[0]->{version} = 2 }), 'backup',
            qr/has version 2, this provider reads version 1/);
    refused('a restore file for a backup', example($restore), 'backup', qr/is for a restore, not a backup/);
};

subtest 'the task' => sub {
    refused('expired', changed($backup, sub { $_[0]->{expires} = '2026-11-17T21:15:00Z' }), 'backup',
            qr/expired at 2026-11-17T21:15:00Z/);
    refused('another task user', example($backup), 'backup',
            qr/is for tasks of abr\@pve!abr-core, this task runs as root\@pam/,
            task => 'task UPID:node1:0014A3F2:04B3AF5C:6AFF3AAC:vzdump:9002:root@pam:');
    refused('not a PVE task', example($backup), 'backup', qr/start only as PVE tasks/, task => 'perl');
    refused('another storage', example($backup), 'backup', qr/is for storage abr, this task uses abr2/,
            storage => 'abr2');

    local $0 = $RESTORE_TASK;
    is_deeply(current_task(), { upid => substr($RESTORE_TASK, 5), node => 'node1', type => 'qmrestore',
                                id => '9010', user => $USER }, 'the task from its UPID');
};

subtest 'values' => sub {
    refused('a folder that climbs out of the share', changed($backup, sub { $_[0]->{repository}->{folder} = '../etc' }),
            'backup', qr/repository\.folder has an invalid value/);
    refused('a share with options in it', changed($backup, sub {
        $_[0]->{repository}->{smb}->{username} = 'backup,uid=0' }), 'backup', qr/smb\.username has an invalid value/);
    refused('a string where a boolean belongs',
            changed($restore, sub { $_[0]->{repository}->{s3}->{path_style} = 'yes' }), 'restore',
            qr/path_style must be true or false/);
    refused('a boolean where a string belongs', changed($backup, sub { $_[0]->{repository}->{path} = JSON::PP::true }),
            'backup', qr/repository\.path must be a single value/);
    refused('compression out of range', changed($backup, sub { $_[0]->{options}->{compression} = 23 }), 'backup',
            qr/options\.compression is out of range/);
    refused('a fleecing storage that is no storage ID',
            changed($backup, sub { $_[0]->{options}->{fleecing_storage} = 'local-lvm;reboot' }), 'backup',
            qr/options\.fleecing_storage has an invalid value/);
    refused('more read threads than the plugin takes',
            changed($restore, sub { $_[0]->{repository}->{s3}->{read_threads} = 65 }), 'restore',
            qr/repository\.s3\.read_threads is out of range/);
    refused('a read-ahead that is not a number',
            changed($restore, sub { $_[0]->{repository}->{s3}->{read_ahead} = 'many' }), 'restore',
            qr/repository\.s3\.read_ahead has an invalid value/);
    refused('a progress timeout of no time',
            changed($backup, sub { $_[0]->{disks}->{'drive-scsi0'}->{progress_timeout} = 0 }), 'backup',
            qr/disks\.drive-scsi0\.progress_timeout is out of range/);
    refused('no disks', changed($backup, sub { $_[0]->{disks} = {} }), 'backup', qr/disks is missing/);
    refused('a disk that is not a drive',
            changed($backup, sub { $_[0]->{disks}->{scsi0} = { name => 'x', bitmap => 'use' } }), 'backup',
            qr/disk 'scsi0' is not a device name/);
    refused('a bitmap mode PVE does not know',
            changed($backup, sub { $_[0]->{disks}->{'drive-scsi0'}->{bitmap} = 'reuse' }), 'backup',
            qr/drive-scsi0\.bitmap has an invalid value/);
    refused('an empty chain', changed($restore, sub { $_[0]->{disks}->{'drive-scsi0'}->{chain} = [] }), 'restore',
            qr/drive-scsi0\.chain is missing/);
    for my $name ('../x', '/x', 'x/', 'a//b', 'a/.b', 'a,b', join('/', ('a') x 9)) {
        refused("a chain name like '$name'",
                changed($restore, sub { $_[0]->{disks}->{'drive-scsi0'}->{chain} = [$name] }), 'restore',
                qr/disks\.drive-scsi0\.chain has an invalid backup name/);
    }
    refused('a chain that holds an object',
            changed($restore, sub { $_[0]->{disks}->{'drive-scsi0'}->{chain} = [{ name => 'x' }] }), 'restore',
            qr/disks\.drive-scsi0\.chain must hold backup names/);
    for my $digests ('a' x 64, [], ['a' x 64, 'b' x 64]) {
        refused('digests that are not one for each backup',
                changed($restore, sub { $_[0]->{disks}->{'drive-scsi0'}->{index_digests} = $digests }), 'restore',
                qr/drive-scsi0\.index_digests must hold a digest or null for each backup of the chain/);
    }
    for my $digest ('', '-', 'A' x 64, 'a' x 63, ('a' x 64) . ',b', ['a' x 64]) {
        refused("a digest like '$digest'",
                changed($restore, sub { $_[0]->{disks}->{'drive-scsi0'}->{index_digests} = [$digest] }), 'restore',
                qr/drive-scsi0\.index_digests has an invalid digest/);
    }
    refused('an S3 repository with an SMB share', changed($restore, sub {
        $_[0]->{repository}->{smb} = { share => '//server/share', username => 'u' } }), 'restore',
        qr/smb goes with mode file/);
    refused('a share password without a share', changed($restore, sub { $_[0]->{secrets}->{smb_password} = 'p' }),
            'restore', qr/smb_password goes with an SMB repository/);
};

subtest 'secrets stay out of messages' => sub {
    my $secret = "not-shown\nsecond line";
    my $run = eval { load(changed($backup, sub { $_[0]->{secrets}->{key} = $secret }), 'backup') };
    like($@, qr/secrets\.key has an invalid value/, 'a key with a newline is refused');
    unlike($@, qr/not-shown/, 'and the message does not show it');
};

subtest 'result files' => sub {
    my $file = "$dir/backup-9002.result.json";
    write_result($file, { format => 'abr-pve-result', status => 'running', disks => {} });
    write_result($file, { format => 'abr-pve-result', status => 'ok', disks => { 'drive-scsi0' => { size => 1 } } });
    is((stat($file))[2] & 07777, 0600, 'readable by its owner only');
    open(my $fh, '<', $file) or die;
    my $result = decode_json(do { local $/; <$fh> });
    is($result->{status}, 'ok', 'the second write replaced the first');
    my @left = glob("$dir/backup-9002.result.json.tmp.*");
    is(scalar(@left), 0, 'no temporary file is left');
};

done_testing();
