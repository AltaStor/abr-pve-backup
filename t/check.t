#!/usr/bin/perl -T
# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
# The check of a repository, with stand-ins for abr-nbd-tool, unshare and mount: it opens an S3 bucket with the run's
# credentials, mounts an SMB share read-only with the run's password and opens its top folder, and says why when the
# node cannot reach either, in the words of a backup that failed the same way.

use strict;
use warnings;

use File::Temp qw(tempdir);
use FindBin;
use Test::More;
use Time::HiRes qw(time);

use PVE::BackupProvider::Plugin::Abr::Check qw(check_repository);

my $BIN = ($FindBin::Bin =~ m/^(.*)$/)[0] . '/bin';
my $dir = (tempdir(CLEANUP => 1) =~ m/^(.*)$/)[0];
$ENV{PATH} = "$dir/bin:$BIN:/usr/bin:/bin";
delete @ENV{qw(IFS CDPATH ENV BASH_ENV)};
$ENV{ABR_TEST_DIR} = $dir;
$PVE::BackupProvider::Plugin::Abr::Command::LIB_DIR = $BIN;
$PVE::BackupProvider::Plugin::Abr::Command::MOUNT_POINT = "$dir/mnt";

sub write_text {
    my ($path, $text, $mode) = @_;

    open(my $fh, '>', $path) or die "$path: $!";
    print {$fh} $text;
    close($fh);
    chmod($mode, $path) if defined($mode);
}

sub read_lines {
    my ($file) = @_;

    open(my $fh, '<', $file) or return [];
    return [map { chomp; $_ } <$fh>];
}

# unshare runs the wrapper as it is, and mount records what it was given, the password from its descriptor included,
# and fails as mount.cifs does for a server that does not answer when the share is named *unreachable*.
mkdir("$dir/bin") or die "$dir/bin: $!";
write_text("$dir/bin/unshare", <<'EOF', 0755);
#!/bin/sh
[ "$1" = --mount ] && [ "$2" = -- ] || exit 1
shift 2
exec "$@"
EOF
write_text("$dir/bin/mount", <<'EOF', 0755);
#!/bin/sh
printf '%s\n' "$@" > "$ABR_TEST_DIR/mount-args"
eval "cat <&$PASSWD_FD" > "$ABR_TEST_DIR/mount-password"
case $3 in *unreachable*)
    printf 'mount error(115): could not connect to 192.0.2.7Unable to find suitable address.\n' >&2
    exit 1 ;;
esac
EOF

my $s3 = {
    mode => 's3', folder => 'abr-backups', path => 'job/9002/session',
    s3 => { endpoint => 'http://s3.example.com:9000', access_key => 'ACCESS', path_style => 1, verify_tls => 1 },
};
my $smb = {
    mode => 'file', folder => 'abr/job/9002', path => 'session',
    smb => { share => '//backup.example.com/share', username => 'backup', version => '3.1.1', seal => 1 },
};
my $secrets = { key => 'the-key', secret_key => 'the-secret', smb_password => 'the-password' };

subtest 'an S3 bucket the node reaches' => sub {
    is(check_repository($s3, $secrets), undef, 'is reachable');
    my $args = join(' ', @{ read_lines("$dir/args-info") });
    is($args, 'info --json --stdin-keys --mode s3 --folder abr-backups --endpoint http://s3.example.com:9000 '
        . '--path-style', 'abr-nbd-tool opens the bucket with the run\'s settings');
    is_deeply(read_lines("$dir/keys-info"), ['access-key', 'secret-key'],
              'and reads the S3 credentials alone on standard input');
    unlike($args, qr/the-|ACCESS/, 'no key on its command line');
};

subtest 'an S3 bucket the node cannot reach' => sub {
    is(check_repository({ %$s3, folder => 'unreachable' }, $secrets),
       "S3 bucket 'unreachable' is not accessible at endpoint http://s3.example.com:9000: curlCode: 28, Timeout was "
       . "reached; Failed to initialize backup manager!; failed to initialize 's3' backup storage at 'unreachable'",
       'says why, as a backup does');
};

subtest 'an SMB share the node reaches' => sub {
    is(check_repository($smb, $secrets), undef, 'is reachable');
    is_deeply(read_lines("$dir/mount-args"), ['-t', 'cifs', '//backup.example.com/share', "$dir/mnt", '-o',
        'username=backup,nosharesock,noperm,dir_mode=0700,file_mode=0600,vers=3.1.1,seal,ro'],
        'the share is mounted read-only with the run\'s account and options');
    is_deeply(read_lines("$dir/mount-password"), ['the-password'], 'mount reads the password from its descriptor');
    is(join(' ', @{ read_lines("$dir/args-info") }), "info --json --mode file --folder $dir/mnt",
       'abr-nbd-tool opens the top folder of the share, without keys');
};

subtest 'an SMB share the node cannot reach' => sub {
    my $share = { %$smb, smb => { %{ $smb->{smb} }, share => '//unreachable.example.com/share' } };
    is(check_repository($share, $secrets), 'mounting //unreachable.example.com/share failed: mount error(115): could '
       . 'not connect to 192.0.2.7; Unable to find suitable address.', 'names the share and mount\'s error');
};

subtest 'a repository that does not answer in time' => sub {
    local $PVE::BackupProvider::Plugin::Abr::Check::TIMEOUT = 1;
    my $started = time();
    is(check_repository({ %$s3, folder => 'slow' }, $secrets), 'the repository did not answer within 1 seconds',
       'is given up');
    cmp_ok(time() - $started, '<', 10, 'soon after the time is up');
};

subtest 'a folder of the node itself' => sub {
    unlink("$dir/args-info");
    is(check_repository({ mode => 'file', folder => "$dir/missing", path => '' }, {}), undef,
       'has nothing to reach');
    ok(!-e "$dir/args-info", 'and abr-nbd-tool does not run');
};

done_testing();
