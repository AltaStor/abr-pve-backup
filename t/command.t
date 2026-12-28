#!/usr/bin/perl -T
# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
# Command lines: abr-nbd-tool for a backup and nbdkit for a restore take every setting of the run file, and neither a
# secret nor the S3 access key ever appears on them; an SMB repository runs them through the mount wrapper. The check of
# a repository opens it with the same settings, and a failure says why in the same words for both.

use strict;
use warnings;

use Test::More;

use PVE::BackupProvider::Plugin::Abr::Command
    qw(tool_keys backup_command check_command nbdkit_command repository_wrapper mount_failure tool_failure);

my $s3 = {
    repository => {
        mode => 's3', folder => 'abr-backups', path => 'pve/9002',
        s3 => { endpoint => 'https://s3.example.com:9000', region => 'us-east-1', access_key => 'ACCESS',
                path_style => 1, verify_tls => 0 },
    },
    options => { compression => 5, bwlimit => 100, parallel_disks => 2,
                 immutability => { mode => 'governance', retention_days => 30 } },
    secrets => { key => 'the-key', secret_key => 'the-secret' },
};
my $smb = {
    repository => {
        mode => 'file', folder => 'abr/repo', path => '',
        smb => { share => '//backup.example.com/share', username => 'backup', domain => 'EXAMPLE', version => '3.1.1',
                 seal => 1 },
    },
    options => { parallel_disks => 1 },
    secrets => { smb_password => 'the-password' },
};

# A command line as one string, for checks that look for a value anywhere in it.
sub line { return join(' ', @{ $_[0] }) }

subtest 'keys for abr-nbd-tool' => sub {
    is(tool_keys($s3->{repository}, $s3->{secrets}), "key=the-key\naccess-key=ACCESS\nsecret-key=the-secret\n\n",
       'S3: the encryption key and the credentials, ended by a blank line');
    is(tool_keys($smb->{repository}, { key => 'k', %{ $smb->{secrets} } }), "key=k\n\n",
       'SMB: the encryption key, without the password of the share');
    is(tool_keys($smb->{repository}, $smb->{secrets}), undef, 'SMB without encryption: nothing for the tool');
};

subtest 'an incremental to S3 with immutability' => sub {
    my $cmd = backup_command($s3, device => 'drive-scsi0', name => 'vm9002-scsi0', bitmap => 'snapshot-access:abr',
                             nbd_path => '/run/qemu-server/9002.backup-access.1//9002-nbd.backup-access', keys => 1);
    is_deeply($cmd, [
        '/usr/lib/abr/abr-nbd-tool', 'backup', '--json', '--stdin-keys',
        '--nbd', '/run/qemu-server/9002.backup-access.1//9002-nbd.backup-access',
        '--export', 'drive-scsi0', '--discard',
        '--mode', 's3', '--folder', 'abr-backups', '--path', 'pve/9002', '--create-folder', '--name', 'vm9002-scsi0',
        '-c', 5, '--type', 'incremental', '--change-id', 'snapshot-access:abr',
        '--immutable', 'governance', '--retention', 30,
        '--endpoint', 'https://s3.example.com:9000', '--region', 'us-east-1', '--path-style', '--no-verify-tls',
        '--bwlimit', 100,
    ], 'every setting');
    unlike(line($cmd), qr/the-key|the-secret|ACCESS/, 'no key on it');
};

subtest 'a full to an SMB share' => sub {
    my $cmd = backup_command($smb, device => 'drive-efidisk0', name => 'vm9002-efidisk0', nbd_path => '/run/x.sock');
    is(line($cmd), '/usr/lib/abr/abr-nbd-tool backup --json --nbd /run/x.sock --export drive-efidisk0 --discard '
        . '--mode file --folder /run/abr/mnt/abr/repo --create-folder --name vm9002-efidisk0',
        'the folder under the private mount, no path, no type, no keys');

    my ($wrapped, $env) = repository_wrapper($smb->{repository}, 7, 0, @$cmd);
    is_deeply([@$wrapped[0 .. 6]], ['unshare', '--mount', '--', 'bash', '-c', $wrapped->[5], 'abr-mount'],
              'a new mount namespace and the wrapper');
    is_deeply([@$wrapped[7 .. 10]], [7, '//backup.example.com/share', '/run/abr/mnt',
        'username=backup,nosharesock,noperm,dir_mode=0700,file_mode=0600,domain=EXAMPLE,vers=3.1.1,seal'],
        'descriptor, share, mount point and options');
    is_deeply([@$wrapped[11 .. $#$wrapped]], $cmd, 'then the command');
    is_deeply($env, { PASSWD_FD => 7 }, 'mount.cifs reads the password from the descriptor');
    unlike(line($wrapped), qr/the-password/, 'no password on it');

    ($wrapped) = repository_wrapper($smb->{repository}, 7, 1, 'true');
    like($wrapped->[10], qr/,ro$/, 'read-only for a restore');
    my ($plain, $none) = repository_wrapper($s3->{repository}, undef, 1, 'true');
    is_deeply([$plain, $none], [['true'], {}], 'S3 needs no mount');
};

subtest 'the check of a repository' => sub {
    is_deeply(check_command($s3->{repository}, keys => 1), [
        '/usr/lib/abr/abr-nbd-tool', 'info', '--json', '--stdin-keys', '--mode', 's3', '--folder', 'abr-backups',
        '--endpoint', 'https://s3.example.com:9000', '--region', 'us-east-1', '--path-style', '--no-verify-tls',
    ], 'S3: the bucket with the settings of a backup, and neither a path nor a key');
    is(line(check_command($smb->{repository})),
       '/usr/lib/abr/abr-nbd-tool info --json --mode file --folder /run/abr/mnt',
       'SMB: the top folder of the share, since the folders of the run may not exist yet');
};

subtest 'why a tool failed' => sub {
    my @unreachable = ("S3 bucket 'b' is not accessible: curlCode: 28", 'Failed to initialize backup manager!',
                       "Error: failed to initialize 's3' backup storage at 'b'");
    is(tool_failure($s3->{repository}, 1 << 8, ['Warning: slow', @unreachable], undef),
       "S3 bucket 'b' is not accessible: curlCode: 28; Failed to initialize backup manager!; "
       . "failed to initialize 's3' backup storage at 'b'", 'the last three lines on standard error');
    is(tool_failure($s3->{repository}, 1 << 8, [], { error => 'no bitmap' }), 'no bitmap',
       'without them, the error of the JSON result');
    is(tool_failure($s3->{repository}, 9, []), 'abr-nbd-tool was ended by SIGKILL', 'or how it ended');
    is(tool_failure($s3->{repository}, undef, [], undef, "cannot fork\n"), 'cannot fork',
       'and first the error that kept it from starting');

    my $refused = 'mount error(13): Permission denied';
    is(tool_failure($smb->{repository}, 32 << 8, [$refused, 'Refer to the mount.cifs(8) manual page (e.g. man '
                    . 'mount.cifs) and kernel log messages (dmesg)']),
       "mounting //backup.example.com/share failed: $refused",
       'a failed mount names the share and mount\'s error, not its pointer to the manual');
    is(mount_failure($smb->{repository},
                     ['mount error(115): could not connect to 192.0.2.7mount error(115): could not connect to '
                      . '192.0.2.8Unable to find suitable address.']),
       'mounting //backup.example.com/share failed: mount error(115): could not connect to 192.0.2.7; '
       . 'mount error(115): could not connect to 192.0.2.8; Unable to find suitable address.',
       'mount.cifs\'s run-on line is split into its parts');
    is(mount_failure($smb->{repository}, []), 'mounting //backup.example.com/share failed: no reason given',
       'and without a line it says so');
};

subtest 'nbdkit for a restore' => sub {
    my $cmd = nbdkit_command($s3, socket => '/run/abr/r.sock', pidfile => '/run/abr/r.pid',
                             chain => ['full', 'inc1', 'inc2'], key_fd => 5, access_fd => 6, secret_fd => 7);
    is_deeply($cmd, [
        'nbdkit', '-f', '-r', '-U', '/run/abr/r.sock', '-P', '/run/abr/r.pid', '--exit-with-parent',
        '/usr/lib/abr/nbdkit-abr-plugin.so', 'folder=abr-backups', 'path=pve/9002', 'chain=full,inc1,inc2', 'key=-5',
        'mode=s3', 'endpoint=https://s3.example.com:9000', 'region=us-east-1', 'access-key=-6',
        'secret-key=-7', 'path-style=true', 'verify-tls=false',
    ], 'S3, with every key from a descriptor');

    my $tuned = { %$s3, repository => { %{ $s3->{repository} },
                                        s3 => { %{ $s3->{repository}->{s3} }, read_threads => 8, read_ahead => 16 } } };
    $cmd = nbdkit_command($tuned, socket => '/run/abr/r.sock', pidfile => '/run/abr/r.pid', chain => ['full']);
    is_deeply([@$cmd[-2, -1]], ['threads=8', 'read-ahead=16'], 'S3, with the threads and read-ahead of the run file');

    $cmd = nbdkit_command($smb, socket => '/run/abr/r.sock', pidfile => '/run/abr/r.pid', chain => ['full']);
    is(line([@$cmd[9 .. $#$cmd]]), 'folder=/run/abr/mnt/abr/repo chain=full', 'SMB: the folder under the mount');

    my ($full, $inc) = ('a' x 64, 'b' x 64);
    my %chain = (socket => '/run/abr/r.sock', pidfile => '/run/abr/r.pid', chain => ['full', 'inc1', 'inc2']);
    $cmd = nbdkit_command($smb, %chain, index_digests => [$full, undef, $inc]);
    is($cmd->[-1], "index-digest=$full,-,$inc", 'the digests of the indexes, and a dash for a backup without one');
    $cmd = nbdkit_command($smb, %chain, index_digests => [undef, undef, undef]);
    is($cmd->[-1], 'chain=full,inc1,inc2', 'nothing to compare when no backup has a digest');
};

done_testing();
