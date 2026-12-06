#!/usr/bin/perl -T
# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
# The package's postinst and LVM's global_filter: PVE's earlier default gets /dev/nbd* rejected as in PVE's current
# default, the old file kept beside it; a filter that rejects NBD devices already, or one an administrator set, stays as
# it is, the latter with a warning; and an lvm.conf that does not validate after the change is put back.

use strict;
use warnings;

use File::Temp qw(tempdir);
use FindBin;
use Test::More;

my $HERE = ($FindBin::Bin =~ m/^(.*)$/)[0];
my $POSTINST = "$HERE/../package/postinst";
my $BIN = "$HERE/postinst-bin";
delete @ENV{qw(IFS CDPATH ENV BASH_ENV)};
my $EARLIER = 'global_filter=["r|/dev/zd.*|","r|/dev/rbd.*|"]';
my $CURRENT = 'global_filter=["r|/dev/zd.*|","r|/dev/rbd.*|","r|/dev/nbd.*|"]';

# An lvm.conf as a PVE node has it: LVM's commented defaults and pve-manager's section at the end.
sub lvm_conf {
    my ($filter, $extra) = @_;
    return "devices {\n\t# global_filter = [ \"a|.*|\" ]\n}\n" . ($extra // '')
        . "devices {\n     # added by pve-manager to avoid scanning ZFS zvols and Ceph rbds\n     $filter\n}\n";
}

# Runs the postinst on an lvm.conf; returns the file afterwards, what the postinst printed and its exit status.
sub configure {
    my ($conf) = @_;
    my $dir = (tempdir(CLEANUP => 1) =~ m/^(.*)$/)[0];
    open(my $fh, '>', "$dir/lvm.conf") or die;
    print {$fh} $conf;
    close($fh);
    local $ENV{LVM_SYSTEM_DIR} = $dir;
    local $ENV{PATH} = "$BIN:/usr/bin:/bin";
    my $output = `sh $POSTINST configure 2>&1`;
    my $status = $?;
    open($fh, '<', "$dir/lvm.conf") or die;
    my $after = do { local $/; <$fh> };
    close($fh);
    return ($after, $output, $status, -e "$dir/lvm.conf.abr-pve-backup");
}

subtest "PVE's earlier default gets NBD devices rejected" => sub {
    my ($after, $output, $status, $kept) = configure(lvm_conf($EARLIER));
    is($status, 0, 'the postinst succeeds');
    is($after, lvm_conf("# $EARLIER\n     # /dev/nbd* rejected by abr-pve-backup, as pve-manager does on new"
        . " installations\n     $CURRENT"), 'the old filter commented out, the current one after it');
    like($output, qr/global_filter rejects NBD devices now/, 'and says so');
    ok($kept, 'with the old lvm.conf beside it');
};

subtest 'a filter that rejects NBD devices already stays' => sub {
    my ($after, $output, $status, $kept) = configure(lvm_conf($CURRENT));
    is($after, lvm_conf($CURRENT), 'unchanged');
    is($output, '', 'quietly');
    ok(!$kept, 'and nothing is copied');
};

subtest "an administrator's filter stays, with a warning" => sub {
    my $own = 'global_filter=["r|/dev/zd.*|","r|/dev/sdz|"]';
    my ($after, $output, $status) = configure(lvm_conf($own));
    is($status, 0, 'the postinst succeeds');
    is($after, lvm_conf($own), 'unchanged');
    like($output, qr{lets LVM scan NBD devices; add "r\|/dev/nbd\.\*\|"}, 'and names the entry to add');
};

subtest 'an lvm.conf that does not validate after the change is put back' => sub {
    my $conf = lvm_conf($EARLIER, "# INVALID\n");
    my ($after, $output, $status, $kept) = configure($conf);
    is($status, 0, 'the postinst succeeds');
    is($after, $conf, 'the old lvm.conf is back');
    like($output, qr/failed; add it by hand/, 'and says so');
    ok(!$kept, 'with no copy left beside it');
};

done_testing();
