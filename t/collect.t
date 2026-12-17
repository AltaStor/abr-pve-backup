#!/usr/bin/perl -T
# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
# abr-node-helper collect-config, run under a scratch root with stand-ins for pvecm, pveversion and a command that
# hangs: each part is a tar that ends with its manifest, whose items match the members; the database is taken only
# when two reads of it are equal and the header of its log stays; the node's files carry restore or reference; links are
# recorded and not followed;
# what is too large, too long or over a limit is listed; nothing on the node is written.

use strict;
use warnings;

use Digest::SHA qw(sha256_hex);
use File::Find;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IPC::Open3;
use JSON::PP;
use POSIX ();
use Symbol qw(gensym);
use Test::More;

$ENV{PATH} = '/usr/bin:/bin';
delete @ENV{qw(IFS CDPATH ENV BASH_ENV SSH_CONNECTION SSH_ORIGINAL_COMMAND ABR_COLLECT_LIMITS)};

my $HELPER = ($FindBin::Bin =~ m/^(.*)$/)[0] . '/../src/abr-node-helper';
my $ROOT = (tempdir(CLEANUP => 1) =~ m/^(.*)$/)[0];
$ENV{ABR_NODE_HELPER_ROOT} = $ROOT;
my $DATABASE = "$ROOT/var/lib/pve-cluster/config.db";

sub write_text {
    my ($path, $text, $mode) = @_;

    my ($folder) = $path =~ m{^(.*)/[^/]+$};
    make_path($folder);
    open(my $fh, '>', $path) or die "$path: $!";
    binmode($fh);
    print {$fh} $text;
    close($fh);
    chmod($mode, $path) if defined($mode);
}

sub link_to {
    my ($target, $path) = @_;

    my ($folder) = $path =~ m{^(.*)/[^/]+$};
    make_path($folder);
    symlink($target, $path) or die "$path: $!";
}

# The node: a name, files of the allowlist, a link, a file over the limit, and accounts.
write_text("$ROOT/etc/hostname", "pve-a.example.net\n");
write_text("$ROOT/etc/hosts", "127.0.0.1 localhost\n192.0.2.11 pve-a.example.net pve-a\n");
write_text("$ROOT/etc/network/interfaces", "auto vmbr0\n");
write_text("$ROOT/etc/ssh/sshd_config", "PermitRootLogin yes\n");
write_text("$ROOT/etc/ssh/ssh_host_ed25519_key", "private\n", 0600);
write_text("$ROOT/etc/ssh/ssh_host_ed25519_key.pub", "ssh-ed25519 AAAA\n");
link_to('/usr/lib/systemd/ssh_config.d/20-systemd-ssh-proxy.conf', "$ROOT/etc/ssh/ssh_config.d/20-systemd-ssh-proxy.conf");
link_to('/etc/pve/priv/authorized_keys', "$ROOT/root/.ssh/authorized_keys");
write_text("$ROOT/etc/zfs/zfs-functions", "functions\n");
write_text("$ROOT/etc/zfs/zpool.cache", "cache\n");
write_text("$ROOT/etc/default/grub", "GRUB_TIMEOUT=5\n");
write_text("$ROOT/etc/apt/sources.list.d/pve.sources", "Types: deb\n");
write_text("$ROOT/etc/apt/auth.conf.d/pve.conf", "machine enterprise.proxmox.com login x password key\n", 0600);
write_text("$ROOT/etc/default/big", 'x' x (2 << 20));
write_text("$ROOT/etc/default/" . ('n' x 240), "long\n");
link_to('/usr/lib/systemd/system/corosync-qdevice.service',
    "$ROOT/etc/systemd/system/multi-user.target.wants/corosync-qdevice.service");
write_text("$ROOT/etc/corosync/qdevice/net/nssdb/cert9.db", "nss\n");
write_text("$ROOT/etc/passwd", "root:x:0:0:root:/root:/bin/bash\nops:x:1000:1000:Ops,,,:/home/ops:/bin/bash\n");

# The cluster: /etc/pve with pmxcfs's own dot files and the links it shows, the corosync files and the database.
write_text("$ROOT/etc/pve/storage.cfg", "dir: local\n\tpath /var/lib/vz\n");
write_text("$ROOT/etc/pve/corosync.conf", "totem {\n  cluster_name: demo\n}\n");
write_text("$ROOT/etc/pve/.members", "{}\n");
write_text("$ROOT/etc/pve/.version", "5\n");
write_text("$ROOT/etc/pve/nodes/pve-a/qemu-server/100.conf", "name: web\n");
write_text("$ROOT/etc/pve/nodes/pve-a/lrm_status", "{}\n");
write_text("$ROOT/etc/pve/priv/authorized_keys", "ssh-ed25519 AAAA abr\n");
link_to('nodes/pve-a', "$ROOT/etc/pve/local");
write_text("$ROOT/etc/corosync/authkey", 'k' x 256, 0400);
write_text("$ROOT/etc/corosync/corosync.conf", "totem {\n  cluster_name: demo\n}\n");
write_text($DATABASE, "SQLite format 3\0db-0", 0600);
write_text("$DATABASE-wal", "wal-0", 0600);

# The stand-ins: pvecm says the node is quorate, pveversion prints a version, lscpu hangs.
write_text("$ROOT/bin/pvecm", "#!/bin/sh\necho 'Quorate:          Yes'\n", 0755);
write_text("$ROOT/bin/pveversion", "#!/bin/sh\necho 'pve-manager: 9.3.1 (running version: 9.3.1/abc)'\n", 0755);
write_text("$ROOT/bin/lscpu", "#!/bin/sh\nsleep 30\n", 0755);

# Every file under the root with its size and time, to show that a collection writes nothing.
sub snapshot {
    my %files;
    find({ no_chdir => 1, wanted => sub {
        my @stat = lstat($File::Find::name);
        $files{$File::Find::name} = "$stat[7]:$stat[9]:$stat[2]";
    } }, $ROOT);
    return \%files;
}

# Runs the helper; returns its exit code, standard output and standard error.
sub helper {
    my (@arguments) = @_;

    my $error = gensym;
    my $pid = open3(my $in, my $out, $error, '/usr/bin/perl', '-T', $HELPER, @arguments);
    close($in);
    binmode($out);
    my $stdout = do { local $/; <$out> } // '';
    my $stderr = do { local $/; <$error> } // '';
    waitpid($pid, 0);
    return ($? >> 8, $stdout, $stderr);
}

# The members of a ustar or pax stream, in order: name, type, content and link target.
sub members_of {
    my ($stream) = @_;

    my (@members, %pax);
    my $offset = 0;
    while ($offset + 512 <= length($stream)) {
        my $header = substr($stream, $offset, 512);
        last if $header eq "\0" x 512;
        my ($name, $size, $type, $link) = unpack('A100 x24 A12 x20 a1 A100', $header);
        $size = oct($size);
        my $content = substr($stream, $offset + 512, $size);
        $offset += 512 + $size + (512 - $size % 512) % 512;
        if ($type eq 'x') {
            %pax = $content =~ m/^[0-9]+ ([a-z]+)=(.*)$/mg;
            next;
        }
        push @members, { name => $pax{path} // $name, type => $type, content => $content,
            link => $pax{linkpath} // $link };
        %pax = ();
    }
    return @members;
}

# Ends a writer that waits for a round the helper did not ask for.
sub end_writer {
    my ($pid) = @_;

    kill('KILL', $pid);
    waitpid($pid, 0);
}

sub collect {
    my ($part) = @_;

    my ($code, $stdout, $stderr) = helper('collect-config', $part);
    is($code, 0, "collect-config $part succeeds") or diag($stderr);
    my @members = members_of($stdout);
    is($members[-1]{name}, 'manifest.json', 'the stream ends with its manifest');
    my $manifest = decode_json(pop(@members)->{content});
    return ($manifest, { map { $_->{name} => $_ } @members }, \@members);
}

# Each item of the manifest is a member of the stream with its size and checksum, and nothing else is.
sub items_match {
    my ($manifest, $members) = @_;

    my %items = map { $_->{path} => $_ } @{ $manifest->{items} };
    is_deeply([sort keys %items], [sort keys %$members], 'the manifest lists every member and nothing else');
    for my $item (values %items) {
        my $member = $members->{ $item->{path} };
        if ($item->{type} eq 'link') {
            is($member->{type}, '2', "$item->{path} is a link");
            is($member->{link}, $item->{link}, "$item->{path} keeps its target");
        } else {
            is(length($member->{content}), $item->{size}, "$item->{path} has its size");
            is(sha256_hex($member->{content}), $item->{sha256}, "$item->{path} has its checksum");
        }
    }
    return \%items;
}

subtest 'the cluster part' => sub {
    my $before = snapshot();
    my ($manifest, $members) = collect('cluster');
    my $items = items_match($manifest, $members);

    is($manifest->{format}, 'abr-pve-collection', 'the format');
    is($manifest->{node}, 'pve-a', 'the node is the first label of /etc/hostname');
    ok($manifest->{quorate}, 'quorate as pvecm says');
    is_deeply($manifest->{database}, { state => 'stable', reads => 2, db_bytes => 20, wal_bytes => 5 },
        'the database is stable after two equal reads');
    is($members->{'cluster/raw/config.db'}{content}, "SQLite format 3\0db-0", 'config.db as it was read');
    is($items->{'cluster/raw/config.db'}{mode}, 0600, 'with its mode');
    ok($items->{'cluster/pve/storage.cfg'}, 'the files of /etc/pve');
    ok($items->{'cluster/pve/nodes/pve-a/lrm_status'}, 'all of them, as the database holds them');
    ok(!grep({ m{^cluster/pve/\.} } keys %$items), "pmxcfs's own dot files are left out");
    is($items->{'cluster/pve/local'}{link}, 'nodes/pve-a', 'a link of /etc/pve is recorded');
    is($items->{'cluster/corosync/authkey'}{mode}, 0400, 'the corosync key with its mode');
    ok(!grep({ exists $_->{how} } values %$items), 'the cluster part has no restore modes');
    ok($manifest->{complete}, 'complete');
    is_deeply(snapshot(), $before, 'nothing on the node was written');
};

# The WAL is a FIFO here: the helper waits on it for every read of the log, so a writer decides what each read gets and
# changes config.db exactly while the helper reads. A step is the log to hand over and, when config.db changes before
# that, its new content. The writer pauses after each step, so that it opens the FIFO again only once the helper has
# closed it and waits for the next one.
sub database_changing {
    my (@steps) = @_;

    my $wal = "$DATABASE-wal";
    unlink($wal);
    POSIX::mkfifo($wal, 0600) or die "mkfifo: $!";
    my $pid = fork() // die "fork: $!";
    if ($pid == 0) {
        for my $step (@steps) {
            my ($log, $database) = @$step;
            open(my $fh, '>', $wal) or POSIX::_exit(1);
            write_text($DATABASE, $database, 0600) if defined($database);
            print {$fh} $log;
            close($fh);
            select(undef, undef, undef, 0.3);
        }
        POSIX::_exit(0);
    }
    return $pid;
}

sub changed {
    my ($round) = @_;

    return [ "wal-$round", "SQLite format 3\0db-$round" ];
}

subtest 'a database that changes while it is read' => sub {
    # The log is read once in a try that finds config.db changed, and twice in the try that is taken.
    my $pid = database_changing((map { changed($_) } 1 .. 3), ['wal-4'], ['wal-4']);
    my ($manifest, $members) = collect('cluster');
    end_writer($pid);
    is($manifest->{database}{state}, 'stable', 'stable once two reads are equal');
    is($manifest->{database}{reads}, 8, 'after three changes, in four tries');
    is($members->{'cluster/raw/config.db'}{content}, "SQLite format 3\0db-3", 'the copy of the stable reads');
    is($members->{'cluster/raw/config.db-wal'}{content}, 'wal-4', 'with the WAL read between them');

    $pid = database_changing(map { changed($_) } 1 .. 10);
    ($manifest, $members) = collect('cluster');
    end_writer($pid);
    is($manifest->{database}{state}, 'unstable', 'unstable after ten tries');
    is($manifest->{database}{reads}, 20, 'each try read config.db twice');
    ok(!grep({ m{^cluster/raw/} } keys %$members), 'no copy of the database is sent');
    like($manifest->{warnings}[0], qr/changed during each of 10 reads/, 'and the manifest says why');
    ok($members->{'cluster/pve/storage.cfg'}, 'the file tree still goes');

    unlink("$DATABASE-wal");
    rename($DATABASE, "$DATABASE.away");
    ($manifest) = collect('cluster');
    is($manifest->{database}{state}, 'missing', 'a node without a database says so');
    rename("$DATABASE.away", $DATABASE);
    write_text("$DATABASE-wal", "wal-0", 0600);
};

subtest 'a log that starts again while it is read' => sub {
    my $pid = database_changing(['old log'], ['new log'], ['new log'], ['new log']);
    my ($manifest, $members) = collect('cluster');
    end_writer($pid);
    is($manifest->{database}{state}, 'stable', 'stable once the header of the log stays');
    is($manifest->{database}{reads}, 4, 'in two tries, although config.db never changed');
    is($members->{'cluster/raw/config.db-wal'}{content}, 'new log', 'with the log that started again');
    unlink("$DATABASE-wal");
    write_text("$DATABASE-wal", "wal-0", 0600);
};

subtest 'a node in no cluster' => sub {
    rename("$ROOT/etc/pve/corosync.conf", "$ROOT/etc/pve/corosync.away");
    my ($manifest) = collect('cluster');
    is($manifest->{quorate}, undef, 'is neither quorate nor not');
    rename("$ROOT/etc/pve/corosync.away", "$ROOT/etc/pve/corosync.conf");
};

subtest 'the node part' => sub {
    local $ENV{ABR_COLLECT_LIMITS} = join(',', 1 << 20, 64 << 20, 3);
    my $before = snapshot();
    my ($manifest, $members) = collect('node');
    my $items = items_match($manifest, $members);
    my $files = 'nodes/pve-a/files';

    is($items->{"$files/etc/hosts"}{how}, 'restore', 'a file a restore copies back');
    is($items->{"$files/etc/network/interfaces"}{how}, 'reference', 'a file kept for reference');
    is($items->{"$files/etc/zfs/zpool.cache"}{how}, 'reference', 'the pool cache in a restore folder is reference');
    is($items->{"$files/etc/zfs/zfs-functions"}{how}, 'restore', 'beside a file of the folder that is restore');
    is($items->{"$files/etc/ssh/ssh_host_ed25519_key"}{mode}, 0600, 'a host key with its mode');
    is($items->{"$files/root/.ssh/authorized_keys"}{link}, '/etc/pve/priv/authorized_keys', 'a link is not followed');
    is($items->{"$files/etc/systemd/system/multi-user.target.wants/corosync-qdevice.service"}{type}, 'link',
        'the link that enables a service');
    ok($items->{"$files/etc/corosync/qdevice/net/nssdb/cert9.db"}, "the node's own QDevice files");
    ok(!$items->{"$files/etc/passwd"}, 'the account files are not taken');
    ok($items->{"$files/etc/apt/sources.list.d/pve.sources"}, 'the package sources are');
    ok(!grep({ m{/etc/apt/auth} } keys %$items), "but not apt's credentials, which hold the subscription key");
    ok(!grep({ $_->{path} =~ m{/etc/apt/auth} } @{ $manifest->{skipped} }), 'nor are they listed as skipped');

    my %skipped = map { $_->{path} => $_ } @{ $manifest->{skipped} };
    is($skipped{'/etc/default/big'}{reason}, 'too-large', 'a file over the limit is listed, not cut');
    is($skipped{'/etc/default/' . ('n' x 240)}{reason}, 'name-too-long', 'so is a name longer than 255 bytes');
    ok($manifest->{complete}, 'the part is still whole');

    my $report = decode_json($members->{'nodes/pve-a/report.json'}{content});
    my %commands = map { join(' ', @{ $_->{argv} }) => $_ } @{ $report->{commands} };
    is($report->{format}, 'abr-pve-report', 'the report');
    like($commands{'pveversion -v'}{stdout}, qr/^pve-manager: 9\.3\.1/, 'a command prints as it did');
    is($commands{'pveversion -v'}{status}, 0, 'with its status');
    is($commands{'smartctl --scan'}{error}, 'not-installed', 'a program that is not there');
    is($commands{lscpu}{error}, 'timeout', 'a command that hangs is ended at the time left');
    is($commands{timedatectl}{error}, 'timeout', 'and the commands after it get no time');
    ok($commands{lscpu}{seconds} < 5, 'within the time of the part');
    is_deeply($report->{accounts}[1], { name => 'ops', uid => 1000, gid => 1000, home => '/home/ops', shell => '/bin/bash' },
        'an account is its name, IDs, home and shell');
    is_deeply(snapshot(), $before, 'nothing on the node was written');
};

subtest 'the part stops at its size limit' => sub {
    local $ENV{ABR_COLLECT_LIMITS} = join(',', 1 << 20, 100, 3);
    my ($manifest, $members) = collect('node');
    ok(!$manifest->{complete}, 'the part is not whole');
    like($manifest->{warnings}[0], qr/stops at its size limit of 100 bytes/, 'the manifest says why');
    is(scalar(grep { $_->{reason} eq 'limit' } @{ $manifest->{skipped} }), 1, 'the file it stopped at is listed');
    ok($members->{'nodes/pve-a/report.json'}, 'the report still goes');
    items_match($manifest, $members);
};

subtest 'requests that are refused' => sub {
    for my $arguments (['collect-config'], ['collect-config', 'all'], ['collect-config', 'node', 'more']) {
        my ($code, $stdout) = helper(@$arguments);
        is($code, 2, "@$arguments is refused");
        is($stdout, '', 'and nothing is sent');
    }
};

done_testing();
