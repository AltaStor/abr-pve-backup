#!/usr/bin/perl -T
# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
# Command lines: abr-nbd-tool for a backup and nbdkit for a restore take every setting of the run file, and no secret
# ever appears on them; an SMB repository runs them through the mount wrapper.

use strict;
use warnings;

use Test::More;

use PVE::BackupProvider::Plugin::Abr::Command qw(tool_keys backup_command nbdkit_command repository_wrapper);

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
    is(tool_keys({ key => 'k', secret_key => 's' }), "key=k\nsecret-key=s\n\n", 'both, ended by a blank line');
    is(tool_keys({ smb_password => 'p' }), undef, 'nothing for the tool');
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
        '--endpoint', 'https://s3.example.com:9000', '--region', 'us-east-1', '--access-key', 'ACCESS',
        '--path-style', '--no-verify-tls', '--bwlimit', 100,
    ], 'every setting');
    unlike(line($cmd), qr/the-key|the-secret/, 'no secret on it');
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

subtest 'nbdkit for a restore' => sub {
    my $cmd = nbdkit_command($s3, socket => '/run/abr/r.sock', pidfile => '/run/abr/r.pid',
                             chain => ['full', 'inc1', 'inc2'], key_fd => 5, secret_fd => 6);
    is_deeply($cmd, [
        'nbdkit', '-f', '-r', '-U', '/run/abr/r.sock', '-P', '/run/abr/r.pid', '--exit-with-parent',
        '/usr/lib/abr/nbdkit-abr-plugin.so', 'folder=abr-backups', 'path=pve/9002', 'chain=full,inc1,inc2', 'key=-5',
        'mode=s3', 'endpoint=https://s3.example.com:9000', 'region=us-east-1', 'access-key=ACCESS',
        'secret-key=-6', 'path-style=true', 'verify-tls=false',
    ], 'S3, with both keys from descriptors');

    my $tuned = { %$s3, repository => { %{ $s3->{repository} },
                                        s3 => { %{ $s3->{repository}->{s3} }, read_threads => 8, read_ahead => 16 } } };
    $cmd = nbdkit_command($tuned, socket => '/run/abr/r.sock', pidfile => '/run/abr/r.pid', chain => ['full']);
    is_deeply([@$cmd[-2, -1]], ['threads=8', 'read-ahead=16'], 'S3, with the threads and read-ahead of the run file');

    $cmd = nbdkit_command($smb, socket => '/run/abr/r.sock', pidfile => '/run/abr/r.pid', chain => ['full']);
    is(line([@$cmd[9 .. $#$cmd]]), 'folder=/run/abr/mnt/abr/repo chain=full', 'SMB: the folder under the mount');
};

done_testing();
