#!/usr/bin/perl -T
# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
# Attaching nbdkit exports to kernel NBD devices: the first free device is taken, a device in use is skipped, also one
# that another NBD user claims between the check and nbd-client, and other failures say why. Each attached device has
# a record of its owner for as long as it stays attached.

use strict;
use warnings;

use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP;
use Test::More;

use PVE::BackupProvider::Plugin::Abr::NbdDevice;

my $BIN = ($FindBin::Bin =~ m/^(.*)$/)[0] . '/bin';
$ENV{PATH} = "$BIN:/usr/bin:/bin";
delete @ENV{qw(IFS CDPATH ENV BASH_ENV)};

my $dir = (tempdir(CLEANUP => 1) =~ m/^(.*)$/)[0];
$ENV{ABR_TEST_DIR} = $dir;
$PVE::BackupProvider::Plugin::Abr::NbdDevice::SYSFS = "$dir/sys";
$PVE::BackupProvider::Plugin::Abr::NbdDevice::LOCK_FILE = "$dir/nbd.lock";
$PVE::BackupProvider::Plugin::Abr::NbdDevice::RECORD_DIR = "$dir/records";

my $OWNER = {
    run => 'restore-9002-1795467995',
    upid => 'UPID:node1:0014A3F2:04B3AF5C:6AFF3AAC:qmrestore:9010:abr@pve!abr-core:',
    pidfile => "$dir/disk.pid",
};

sub write_file {
    my ($path, $text) = @_;
    open(my $fh, '>', $path) or die "$path: $!";
    print {$fh} $text;
    close($fh);
}

sub read_record {
    my ($index) = @_;
    open(my $fh, '<', "$dir/records/nbd$index.json") or return undef;
    return decode_json(do { local $/; <$fh> });
}

sub records { return [map { m{/(nbd[0-9]+)\.json$} } glob("$dir/records/*")] }

# A node with three devices, none in use, and nothing claimed, broken or stuck.
sub fresh_node {
    unlink("$dir/nbd-taken", "$dir/nbd-broken", "$dir/nbd-stuck", map { m/^(.*)$/ } glob("$dir/records/*"));
    make_path("$dir/sys/module/nbd/parameters");
    write_file("$dir/sys/module/nbd/parameters/nbds_max", "3\n");
    for my $index (0 .. 2) {
        make_path("$dir/sys/block/nbd$index");
        unlink("$dir/sys/block/nbd$index/pid", "$dir/sys/block/nbd$index/size");
    }
}

sub attach { return PVE::BackupProvider::Plugin::Abr::NbdDevice::attach("$dir/disk.sock", $OWNER) }
sub detach { return PVE::BackupProvider::Plugin::Abr::NbdDevice::detach(@_) }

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
    is_deeply(records(), ['nbd1'], 'with a record of nbd1 alone');
};

subtest 'another failure says why and tries no further device' => sub {
    fresh_node();
    write_file("$dir/nbd-broken", "nbd0\n");
    eval { attach() };
    like($@, qr{^attaching /dev/nbd0 failed: }, 'the device and the failure');
    ok(!-e "$dir/sys/block/nbd1/pid", 'nbd1 is left alone');
    is_deeply(records(), [], 'and no record is left');
};

subtest 'a node whose devices are all in use says so' => sub {
    fresh_node();
    write_file("$dir/sys/block/nbd$_/pid", "100\n") for 0 .. 2;
    eval { attach() };
    like($@, qr/^all 3 kernel NBD devices are in use/, 'all three');
};

subtest 'an attached device has a record of its owner until it is detached' => sub {
    fresh_node();
    is(attach(), '/dev/nbd0', 'nbd0');
    my $kernel_pid = (read_record(0) // {})->{nbd_pid};
    is_deeply(read_record(0), { %$OWNER, device => '/dev/nbd0', socket => "$dir/disk.sock", nbd_pid => $kernel_pid },
              'the run, the task, nbdkit\'s socket and pidfile');
    open(my $fh, '<', "$dir/sys/block/nbd0/pid") or die;
    chomp(my $named = <$fh>);
    is($kernel_pid, $named, 'and the process the kernel names for the device');
    is((stat("$dir/records/nbd0.json"))[2] & 07777, 0600, 'readable by root only');

    detach('/dev/nbd0');
    ok(!-e "$dir/sys/block/nbd0/pid", 'detached');
    is_deeply(records(), [], 'and its record is gone');
};

subtest 'a device that does not detach keeps its record' => sub {
    fresh_node();
    attach();
    write_file("$dir/nbd-stuck", "nbd0\n");
    eval { detach('/dev/nbd0') };
    ok($@, 'the detach fails');
    is_deeply(records(), ['nbd0'], 'and abr-node-helper still finds the device');
};

done_testing();
