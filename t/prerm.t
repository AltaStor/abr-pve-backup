#!/usr/bin/perl -T
# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
# The package's prerm and the "abr" storage, with stand-ins for pvesh and pvesm: the storage leaves PVE's configuration
# with the last node of the cluster that has the package, and stays, with the nodes named, while another node has it
# or does not answer. An upgrade leaves it alone, and nothing stops the removal.

use strict;
use warnings;

use File::Temp qw(tempdir);
use FindBin;
use JSON::PP;
use Test::More;

my $HERE = ($FindBin::Bin =~ m/^(.*)$/)[0];
my $PRERM = "$HERE/../package/prerm";
delete @ENV{qw(IFS CDPATH ENV BASH_ENV)};

my $ABR = { storage => 'abr', type => 'abr', content => 'backup' };
my $LOCAL = { storage => 'local', type => 'dir', content => 'iso,backup' };

sub write_text {
    my ($path, $text, $mode) = @_;

    open(my $fh, '>', $path) or die "$path: $!";
    print {$fh} $text;
    close($fh);
    chmod($mode, $path) if defined($mode);
}

# A scratch folder with the stand-ins: pvesh answers a GET of a path from the file named after it, and fails without
# one; pvesm logs its arguments and fails when pvesm.fail exists.
sub scratch {
    my $dir = (tempdir(CLEANUP => 1) =~ m/^(.*)$/)[0];
    mkdir("$dir/bin") or die;
    write_text("$dir/bin/pvesh", <<'EOF', 0755);
#!/bin/sh
[ "$1" = get ] || exit 2
file="$ABR_TEST_DIR/$(echo "$2" | tr / _).json"
[ -f "$file" ] || { echo "no answer for $2" >&2; exit 1; }
cat "$file"
EOF
    write_text("$dir/bin/pvesm", <<'EOF', 0755);
#!/bin/sh
echo "$*" >> "$ABR_TEST_DIR/pvesm.log"
[ ! -e "$ABR_TEST_DIR/pvesm.fail" ]
EOF
    return $dir;
}

# What PVE answers in a scratch folder: the storages, the cluster's nodes, and the storages each other node lists.
sub answers {
    my ($dir, %answer) = @_;

    for my $path (keys %answer) {
        write_text("$dir/" . ($path =~ s{/}{_}gr) . '.json', encode_json($answer{$path}));
    }
}

sub member {
    my ($name, %flags) = @_;
    return { type => 'node', name => $name, local => $flags{local} ? 1 : 0, online => $flags{offline} ? 0 : 1 };
}

# Runs the prerm; returns what it printed, its exit status and the pvesm commands it ran.
sub prerm {
    my ($dir, $action) = @_;

    local $ENV{PATH} = "$dir/bin:/usr/bin:/bin";
    local $ENV{ABR_TEST_DIR} = $dir;
    my $output = `/usr/bin/perl $PRERM $action 2>&1`;
    my $status = $?;
    open(my $fh, '<', "$dir/pvesm.log") or return ($output, $status, []);
    my @commands = map { chomp; $_ } <$fh>;
    close($fh);
    return ($output, $status, \@commands);
}

subtest 'a standalone node removes the storage' => sub {
    my $dir = scratch();
    answers($dir, '/storage' => [$LOCAL, $ABR], '/cluster/status' => [member('pve1', local => 1)]);
    my ($output, $status, $commands) = prerm($dir, 'remove');
    is($status, 0, 'the prerm succeeds');
    is_deeply($commands, ['remove abr'], 'pvesm removes the storage');
    like($output, qr/removed the abr storage from PVE's configuration, since no other node of the cluster has/,
         'and says so');
};

subtest 'the last node of a cluster with the package removes the storage' => sub {
    my $dir = scratch();
    answers($dir, '/storage' => [$LOCAL, $ABR],
            '/cluster/status' => [{ type => 'cluster', name => 'c1' }, member('pve1', local => 1), member('pve2')],
            '/nodes/pve2/storage' => [$LOCAL]);
    is_deeply((prerm($dir, 'remove'))[2], ['remove abr'], 'since the other node lists no abr storage');
};

subtest 'a node with the package keeps the storage' => sub {
    my $dir = scratch();
    answers($dir, '/storage' => [$LOCAL, $ABR],
            '/cluster/status' => [member('pve1', local => 1), member('pve2'), member('pve3')],
            '/nodes/pve2/storage' => [$LOCAL, $ABR], '/nodes/pve3/storage' => [$ABR]);
    my ($output, $status, $commands) = prerm($dir, 'remove');
    is($status, 0, 'the prerm succeeds');
    is_deeply($commands, [], 'pvesm is not asked');
    my $expected = "the abr storage stays in PVE's configuration, since nodes pve2, pve3 still have the package. PVE "
        . "on this node warns \"unsupported type 'abr'\" while it stays, unless the package is installed here again. "
        . 'The storage goes when the package is removed from the last of them';
    like($output, qr/\Q$expected\E/, 'and names them');
};

subtest 'a node that does not answer keeps the storage' => sub {
    my $dir = scratch();
    answers($dir, '/storage' => [$ABR],
            '/cluster/status' => [member('pve1', local => 1), member('pve2', offline => 1), member('pve3')]);
    my ($output, $status, $commands) = prerm($dir, 'remove');
    is_deeply($commands, [], 'offline, or online without an answer: the storage stays');
    like($output, qr/since nodes pve2, pve3 did not answer\..*remove the storage with: pvesm remove abr/s,
         'and the command that removes it is given');

    answers($dir, '/nodes/pve3/storage' => [$ABR]);
    like((prerm($dir, 'remove'))[0], qr/since node pve3 still has the package and node pve2 did not answer/,
         'both reasons at once');
};

subtest 'the storages of backup servers go with the shared one' => sub {
    my $dir = scratch();
    my $own = { storage => 'abr-inv1', type => 'abr', content => 'backup' };
    answers($dir, '/storage' => [$LOCAL, $ABR, $own], '/cluster/status' => [member('pve1', local => 1)]);
    my ($output, $status, $commands) = prerm($dir, 'remove');
    is_deeply($commands, ['remove abr', 'remove abr-inv1'], 'each is removed');
    like($output, qr/removed the abr-inv1 storage from PVE's configuration/, 'and named');

    $dir = scratch();
    answers($dir, '/storage' => [$own], '/cluster/status' => [member('pve1', local => 1), member('pve2')],
            '/nodes/pve2/storage' => [$own]);
    ($output, $status, $commands) = prerm($dir, 'remove');
    is_deeply($commands, [], 'a server\'s own storage alone keeps the package on another node');
    like($output, qr/the abr-inv1 storage stays in PVE's configuration, since node pve2 still has the package/,
         'and says so');
};

subtest 'nothing to do' => sub {
    my $dir = scratch();
    answers($dir, '/storage' => [$LOCAL, $ABR], '/cluster/status' => [member('pve1', local => 1)]);
    for my $action (qw(upgrade failed-upgrade deconfigure)) {
        my ($output, $status, $commands) = prerm($dir, $action);
        is_deeply([$output, $status, $commands], ['', 0, []], "$action leaves the storage alone");
    }

    answers($dir, '/storage' => [$LOCAL]);
    is_deeply([prerm($dir, 'remove')], ['', 0, []], 'a cluster without the storage');
    answers($dir, '/storage' => [{ storage => 'abr', type => 'dir' }]);
    is_deeply((prerm($dir, 'remove'))[2], [], 'and a storage of another type that is named abr');
};

subtest 'what fails does not stop the removal' => sub {
    my $dir = scratch();
    my ($output, $status, $commands) = prerm($dir, 'remove');
    is($status, 0, 'PVE that does not answer');
    like($output, qr/could not be read, so its storages of type abr stay in it\. .* pvesm remove <name>/,
         'says what to do');

    answers($dir, '/storage' => [$ABR], '/cluster/status' => [member('pve1', local => 1)]);
    write_text("$dir/pvesm.fail", '');
    ($output, $status) = prerm($dir, 'remove');
    is($status, 0, 'pvesm that fails');
    like($output, qr/removing the abr storage failed; remove it with: pvesm remove abr/, 'says what to do');
};

done_testing();
