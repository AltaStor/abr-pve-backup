#!/usr/bin/perl -T
# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
# Attaching nbdkit exports to kernel NBD devices: the first free device is taken, a device in use is skipped, also one
# that another NBD user claims between the check and nbd-client, and other failures say why.

use strict;
use warnings;

use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use Test::More;

use PVE::BackupProvider::Plugin::Abr::NbdDevice;

my $BIN = ($FindBin::Bin =~ m/^(.*)$/)[0] . '/bin';
$ENV{PATH} = "$BIN:/usr/bin:/bin";
delete @ENV{qw(IFS CDPATH ENV BASH_ENV)};

my $dir = (tempdir(CLEANUP => 1) =~ m/^(.*)$/)[0];
$ENV{ABR_TEST_DIR} = $dir;
$PVE::BackupProvider::Plugin::Abr::NbdDevice::SYSFS = "$dir/sys";
$PVE::BackupProvider::Plugin::Abr::NbdDevice::LOCK_FILE = "$dir/nbd.lock";

sub write_file {
    my ($path, $text) = @_;
    open(my $fh, '>', $path) or die "$path: $!";
    print {$fh} $text;
    close($fh);
}

# A node with three devices, none in use, and nothing claimed or broken.
sub fresh_node {
    unlink("$dir/nbd-taken", "$dir/nbd-broken");
    make_path("$dir/sys/module/nbd/parameters");
    write_file("$dir/sys/module/nbd/parameters/nbds_max", "3\n");
    for my $index (0 .. 2) {
        make_path("$dir/sys/block/nbd$index");
        unlink("$dir/sys/block/nbd$index/pid", "$dir/sys/block/nbd$index/size");
    }
}

sub attach { return PVE::BackupProvider::Plugin::Abr::NbdDevice::attach("$dir/disk.sock") }

subtest 'the first free device is attached' => sub {
    fresh_node();
    is(attach(), '/dev/nbd0', 'nbd0');
    ok(-e "$dir/sys/block/nbd0/pid", 'and is in use');
};

subtest 'a device in use is skipped' => sub {
    fresh_node();
    write_file("$dir/sys/block/nbd0/pid", "100\n");
    is(attach(), '/dev/nbd1', 'nbd1');
};

subtest 'a device another NBD user claims meanwhile is skipped' => sub {
    fresh_node();
    write_file("$dir/nbd-taken", "nbd0\n");
    is(attach(), '/dev/nbd1', 'nbd1, after nbd0 was taken');
};

subtest 'another failure says why and tries no further device' => sub {
    fresh_node();
    write_file("$dir/nbd-broken", "nbd0\n");
    eval { attach() };
    like($@, qr{^attaching /dev/nbd0 failed: }, 'the device and the failure');
    ok(!-e "$dir/sys/block/nbd1/pid", 'nbd1 is left alone');
};

subtest 'a node whose devices are all in use says so' => sub {
    fresh_node();
    write_file("$dir/sys/block/nbd$_/pid", "100\n") for 0 .. 2;
    eval { attach() };
    like($@, qr/^all 3 kernel NBD devices are in use/, 'all three');
};

done_testing();
