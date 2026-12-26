#!/usr/bin/perl -T
# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
# abr-node-helper, run under a scratch root with stand-ins for dpkg, apt-get, pveum, nbd-client and qm: each command
# does what it should with valid requests and refuses the rest, a run's secrets go only to the task the run file names,
# what a killed restore leaves is released only once its task is gone, and the repository of a run is checked with its
# secrets before its task starts.

use strict;
use warnings;

use File::Path qw(make_path);
use File::Temp qw(tempdir tempfile);
use FindBin;
use IO::Socket::UNIX;
use IPC::Open3;
use JSON::PP;
use POSIX ();
use Socket qw(SOCK_STREAM);
use Symbol qw(gensym);
use Test::More;
use Time::HiRes ();

$ENV{PATH} = '/usr/bin:/bin';
delete @ENV{qw(IFS CDPATH ENV BASH_ENV SSH_CONNECTION SSH_ORIGINAL_COMMAND)};

my $HELPER = ($FindBin::Bin =~ m/^(.*)$/)[0] . '/../src/abr-node-helper';
my $ROOT = (tempdir(CLEANUP => 1) =~ m/^(.*)$/)[0];
$ENV{ABR_NODE_HELPER_ROOT} = $ROOT;
my ($NODE) = (POSIX::uname())[1] =~ m/^([^.]+)/;
my $USER = 'abr@pve!altastor-inv1';
make_path("$ROOT/run", "$ROOT/var/tmp", "$ROOT/etc/pve/priv");

sub write_text {
    my ($path, $text, $mode) = @_;

    my ($folder) = $path =~ m{^(.*)/[^/]+$};
    make_path($folder);
    open(my $fh, '>', $path) or die "$path: $!";
    print {$fh} $text;
    close($fh);
    chmod($mode, $path) if defined($mode);
}

sub read_text {
    my ($path) = @_;

    open(my $fh, '<', $path) or return undef;
    local $/;
    return scalar(<$fh>);
}

# The stand-ins: dpkg-query reports what apt-get "installed", apt-get and dpkg-deb read the fields of a package that
# is a text file, apt-get purges and removes packages from the lists of a scratch root and ends the services that
# reload-ends names, as name or name=state, systemctl keeps the state of each service in a file of services/, and pveum
# lists the tokens of tokens.json and logs what it removes.
write_text("$ROOT/bin/dpkg-query", <<'EOF', 0755);
#!/bin/sh
root=$(dirname "$0")/..
[ -f "$root/installed" ] || exit 1
state=$(cat "$root/state" 2>/dev/null || echo 'install ok installed')
case "$3" in
*Version*) printf '%s %s' "$state" "$(cat "$root/installed")" ;;
*) printf '%s' "$state" ;;
esac
EOF
write_text("$ROOT/bin/dpkg", <<'EOF', 0755);
#!/bin/sh
[ "$1" = --print-architecture ] && { echo amd64; exit 0; }
exec /usr/bin/dpkg "$@"
EOF
write_text("$ROOT/bin/dpkg-deb", <<'EOF', 0755);
#!/bin/sh
[ "$1" = -f ] || exit 2
grep -q '^Package: ' "$2" || exit 2
grep -E '^(Package|Architecture|Version): ' "$2"
EOF
write_text("$ROOT/bin/apt-get", <<'EOF', 0755);
#!/bin/sh
root=$(dirname "$0")/..
echo "apt-get $*" >> "$root/apt.log"
for file; do :; done
case " $* " in
*" install "* | *" purge abr-pve-backup "*)
    for service in $(cat "$root/reload-ends" 2>/dev/null); do
        echo "$service" | { IFS== read -r name state; echo "${state:-inactive}" > "$root/services/$name"; }
    done ;;
esac
case " $* " in
*" -s -q autoremove "*)
    # What autoremove would take: unneeded, to which a purge adds the dependencies in brought-in.
    [ -f "$root/unneeded" ] && sed 's/.*/Remv & [1.0-1]/' "$root/unneeded"
    exit 0 ;;
*" purge abr-pve-backup "*)
    [ -f "$root/apt-fails" ] && { cat "$root/apt-fails"; exit 100; }
    rm -f "$root/installed"
    [ -f "$root/brought-in" ] && cat "$root/brought-in" >> "$root/unneeded"
    exit 0 ;;
*" purge "*)
    shift 5
    for name; do
        grep -vx "$name" "$root/unneeded" > "$root/unneeded.new"
        mv "$root/unneeded.new" "$root/unneeded"
    done
    exit 0 ;;
esac
grep -q FAIL "$file" && { echo "E: broken package"; exit 100; }
sed -n 's/^Version: //p' "$file" > "$root/installed"
mkdir -p "$root/usr/share/perl5/PVE/Storage/Custom"
rm -f "$root/usr/share/perl5/PVE/Storage/Custom/AbrPlugin.pm"
echo "package PVE::Storage::Custom::AbrPlugin;" > "$root/usr/share/perl5/PVE/Storage/Custom/AbrPlugin.pm"
echo "Setting up abr-pve-backup"
EOF
write_text("$ROOT/bin/systemctl", <<'EOF', 0755);
#!/bin/sh
root=$(dirname "$0")/..
for service; do :; done
case "$1" in
show) cat "$root/services/$service" 2>/dev/null || echo inactive ;;
start)
    echo "$service" >> "$root/started.log"
    [ -f "$root/services/$service.broken" ] && { echo failed > "$root/services/$service"; exit 1; }
    echo active > "$root/services/$service" ;;
*) exit 2 ;;
esac
EOF
# pvesh lists the storages of storages.json, and pvesm logs what it is asked to do.
write_text("$ROOT/bin/pvesh", <<'EOF', 0755);
#!/bin/sh
root=$(dirname "$0")/..
[ "$1 $2" = "get /storage" ] || exit 2
cat "$root/storages.json" 2>/dev/null || echo '[]'
EOF
write_text("$ROOT/bin/pvesm", <<'EOF', 0755);
#!/bin/sh
root=$(dirname "$0")/..
echo "$*" >> "$root/pvesm.log"
EOF
write_text("$ROOT/bin/pveum", <<'EOF', 0755);
#!/bin/sh
root=$(dirname "$0")/..
case "$3" in
    list) cat "$root/tokens.json" 2>/dev/null || echo '[]' ;;
    remove) echo "removed $4 $5" >> "$root/pveum.log" ;;
esac
EOF

# Options for perl, such as where the package's modules and their stand-ins are.
our @PERL_OPTIONS;

# Runs the helper with input on standard input; returns its exit code, standard output and standard error.
sub helper {
    my ($input, @arguments) = @_;

    my $error = gensym;
    my $pid = open3(my $in, my $out, $error, '/usr/bin/perl', '-T', @PERL_OPTIONS, $HELPER, @arguments);
    binmode($in);
    print {$in} $input if defined($input);
    close($in);
    my $stdout = do { local $/; <$out> } // '';
    my $stderr = do { local $/; <$error> } // '';
    waitpid($pid, 0);
    return ($? >> 8, $stdout, $stderr);
}

sub answer_of {
    my ($code, $stdout, $stderr) = helper(@_);
    is($code, 0, "@_[1 .. $#_] succeeds") or diag($stderr);
    return eval { decode_json($stdout) } // {};
}

subtest 'version and the request' => sub {
    my $version = answer_of(undef, 'version');
    require PVE::BackupProvider::Plugin::Abr;
    is($version->{helper}, $PVE::BackupProvider::Plugin::Abr::VERSION, 'the helper has the package\'s version');
    is($version->{package}, undef, 'no package yet');
    is($version->{architecture}, 'amd64', 'the node\'s architecture, which abr-core picks the package by');

    local $ENV{SSH_ORIGINAL_COMMAND} = '/usr/bin/perl -T /etc/pve/priv/abr-node-helper version';
    my ($code, $stdout) = helper(undef);
    is(eval { decode_json($stdout)->{helper} }, $version->{helper}, 'the way abr-core calls it under SSH');
    for my $request ('version; rm -rf /', 'sftp', 'put-run a b c d e', '', 'version $(id)', 'nbd-devices x',
                     'get-result', 'remove-run backup-9002 backup-9003') {
        local $ENV{SSH_ORIGINAL_COMMAND} = $request;
        my ($code) = helper(undef);
        is($code, 2, "refused: '$request'");
    }
};

subtest 'run and result files' => sub {
    my $run = encode_json({ format => 'abr-pve-run', version => 1, kind => 'backup' });
    is_deeply(answer_of($run, 'put-run', 'backup-9002.json'), { written => 'backup-9002.json' }, 'a run file');
    is(read_text("$ROOT/run/abr/backup-9002.json"), $run, 'with its content');
    is((stat("$ROOT/run/abr/backup-9002.json"))[2] & 07777, 0600, 'readable by its owner only');
    is((stat("$ROOT/run/abr"))[2] & 07777, 0700, 'in a folder of its owner only');

    for my $case (['../etc/passwd', $run], ['backup-1.json', $run], ['backup-9002.result.json', $run],
                  ['backup-9002.json', 'not json'], ['backup-9002.json', '{"format":"other"}']) {
        my ($code) = helper($case->[1], 'put-run', $case->[0]);
        is($code, 2, "refused: put-run $case->[0] with " . substr($case->[1], 0, 12));
    }

    write_text("$ROOT/run/abr/backup-9002.result.json", '{"status":"ok"}');
    my ($code, $stdout) = helper(undef, 'get-result', 'backup-9002.result.json');
    is_deeply([$code, $stdout], [0, '{"status":"ok"}'], 'a result file');
    is((helper(undef, 'get-result', 'backup-9003.result.json'))[0], 3, 'no such result file');
    is((helper(undef, 'get-result', 'backup-9002.json'))[0], 2, 'a run file is not a result file');

    write_text("$ROOT/run/abr/backup-9002.log", 'log');
    write_text("$ROOT/run/abr/backup-9002.stop", "run-1\n");
    is_deeply(answer_of(undef, 'remove-run', 'backup-9002'),
              { removed => ['backup-9002.json', 'backup-9002.result.json', 'backup-9002.log', 'backup-9002.stop'] },
              'all four removed');
    is((helper(undef, 'remove-run', 'backup-9002.json'))[0], 2, 'remove-run takes the name of the run');
};

subtest 'a stop of a backup run' => sub {
    is_deeply(answer_of(undef, 'stop-run', 'backup-9002', 'run-1'),
              { requested => JSON::PP::true, run_file => JSON::PP::false }, 'is asked for, also without a run file');
    is(read_text("$ROOT/run/abr/backup-9002.stop"), "run-1\n", 'the stop file names the run');
    is((stat("$ROOT/run/abr/backup-9002.stop"))[2] & 07777, 0600, 'readable by its owner only');

    my $run = encode_json({ format => 'abr-pve-run', version => 1, kind => 'backup' });
    answer_of($run, 'put-run', 'backup-9002.json');
    ok(!-e "$ROOT/run/abr/backup-9002.stop", 'a new run file of the VM drops an earlier stop');
    is(answer_of(undef, 'stop-run', 'backup-9002', 'run-2')->{run_file}, JSON::PP::true, 'which is there');
    answer_of(undef, 'remove-run', 'backup-9002');

    for my $request (['restore-9002-1795467995', 'run-1'], ['backup-9002', 'run 1'], ['backup-9002', '-run'],
                     ['backup-9002'], ['backup-9002', 'run-1', 'more'], ['../backup-9002', 'run-1']) {
        is((helper(undef, 'stop-run', @$request))[0], 2, "refused: stop-run @$request");
    }
};

subtest 'the package' => sub {
    my $package = "Package: abr-pve-backup\nArchitecture: amd64\nVersion: 0.1.5\n";
    is_deeply(answer_of($package, 'install-package'), { installed => '0.1.5' }, 'installed');
    like(read_text("$ROOT/apt.log"), qr{install -y -q -o DPkg::Lock::Timeout=300 \Q$ROOT\E/var/tmp/abr-pve-backup-\w+\.deb},
         'by apt-get from a file of its own');
    is_deeply(answer_of(undef, 'version')->{package}, '0.1.5', 'version names it');
    is_deeply(answer_of(undef, 'package-status', '0.1.5'), { installed => '0.1.5', current => JSON::PP::true },
              'current');
    is_deeply(answer_of(undef, 'package-status', '0.1.10'), { installed => '0.1.5', current => JSON::PP::false },
              'older than 0.1.10, compared as Debian does');

    for my $case (["Package: other\nArchitecture: amd64\nVersion: 1\n", 2, 'another package'],
                  ["Package: abr-pve-backup\nArchitecture: arm64\nVersion: 1\n", 2, 'another architecture'],
                  ["not a package", 2, 'not a package'],
                  ["Package: abr-pve-backup\nArchitecture: amd64\nVersion: 0.2.0\nFAIL\n", 1, 'apt-get failing']) {
        my ($code, $stdout, $stderr) = helper($case->[0], 'install-package');
        is($code, $case->[1], "$case->[2]: exit code $case->[1]");
    }
    is(read_text("$ROOT/installed"), "0.1.5\n", 'and the installed version stays');
    my @left = glob("$ROOT/var/tmp/*");
    is_deeply(\@left, [], 'no package file left behind');
};

# A worker of PVE's API daemons under the scratch root, started some seconds after boot. The node has been up for 1000 s
# whenever the helper looks, so a worker started at 1030 s is always newer than the package it has just installed.
sub api_worker {
    my ($pid, $name, $seconds) = @_;

    my $ticks = POSIX::sysconf(POSIX::_SC_CLK_TCK()) || 100;
    my $start = int($seconds * $ticks);
    write_text("$ROOT/proc/$pid/stat",
               "$pid (" . substr($name, 0, 15) . ") S 1 $pid $pid 0 -1 4194624 0 0 0 0 0 0 0 0 20 0 1 0 $start 0 0\n");
    write_text("$ROOT/proc/$pid/cmdline", "$name\0");
}

# Runs code in a child process after a delay, as PVE's daemons go on while the helper waits.
sub later {
    my ($delay, $code) = @_;

    my $pid = fork() // die "fork: $!";
    return $pid if $pid;
    select(undef, undef, undef, $delay);
    $code->();
    POSIX::_exit(0);
}

sub since {
    my ($started) = @_;
    return Time::HiRes::time() - $started;
}

subtest 'the answer about the package waits until PVE\'s daemons have loaded it' => sub {
    write_text("$ROOT/proc/uptime", "1000.00 3000.00\n");
    my $plugin = "$ROOT/usr/share/perl5/PVE/Storage/Custom/AbrPlugin.pm";

    # Workers from before the install that no reload replaces, a daemon's master, and a stopping worker of pveproxy,
    # which serves a console and passes protected requests to pvedaemon.
    api_worker(4101, 'pvedaemon worker', 500);
    api_worker(4102, 'pveproxy worker', 500);
    api_worker(4103, 'pvedaemon', 20);
    api_worker(4104, 'pveproxy worker (shutdown)', 500);
    my $started = Time::HiRes::time();
    is_deeply(answer_of("Package: abr-pve-backup\nArchitecture: amd64\nVersion: 0.1.6\n", 'install-package'),
              { installed => '0.1.6', old_workers => ['pvedaemon worker 4101', 'pveproxy worker 4102'] },
              'workers from before the install are named when no reload has replaced them');
    cmp_ok(since($started), '>=', 1.5, 'once the reload\'s time is over');

    # The reload: the master starts new workers, the old worker of pveproxy stops, and the old worker of pvedaemon hands
    # the connection it holds to a stopping one, which ends half a second later.
    $started = Time::HiRes::time();
    my $reload = later(0.5, sub {
        api_worker(4111, 'pvedaemon worker', 1030);
        api_worker(4112, 'pveproxy worker', 1030);
        api_worker(4102, 'pveproxy worker (shutdown)', 500);
        api_worker(4113, 'pvedaemon worker (shutdown)', 1030);
        unlink("$ROOT/proc/4101/cmdline");
        select(undef, undef, undef, 0.5);
        unlink("$ROOT/proc/4113/cmdline");
    });
    is_deeply(answer_of("Package: abr-pve-backup\nArchitecture: amd64\nVersion: 0.1.7\n", 'install-package'),
              { installed => '0.1.7' }, 'an install is answered once the reload has replaced every worker');
    cmp_ok(since($started), '>=', 1, 'not before the stopping worker of pvedaemon is gone');
    waitpid($reload, 0);

    # Another request has just installed the package, and the reload it causes is under way.
    api_worker(4121, 'pvedaemon worker', 500);
    utime(undef, undef, $plugin);
    $started = Time::HiRes::time();
    $reload = later(0.5, sub { unlink("$ROOT/proc/4121/cmdline") });
    is_deeply(answer_of(undef, 'package-status', '0.1.7'), { installed => '0.1.7', current => JSON::PP::true },
              'a current package is reported once the reload is done');
    cmp_ok(since($started), '>=', 0.5, 'not before');
    waitpid($reload, 0);

    api_worker(4122, 'pvedaemon worker', 500);
    utime(undef, undef, $plugin);
    $started = Time::HiRes::time();
    is_deeply(answer_of(undef, 'package-status', '0.1.10'), { installed => '0.1.7', current => JSON::PP::false },
              'an older one is reported at once');
    cmp_ok(since($started), '<', 1, 'as it is installed anew');

    unlink($plugin);
    is_deeply(answer_of(undef, 'package-status', '0.1.7'), { installed => '0.1.7', current => JSON::PP::true },
              'without the storage plugin nothing is waited for');

    File::Path::remove_tree(map { "$ROOT/proc/$_" } qw(4101 4102 4103 4104 4111 4112 4113 4121 4122));
    unlink("$ROOT/proc/uptime");
};

# The services as systemd has them, and the ones that end in the reload the next apt-get causes.
sub services {
    my ($states, @ending) = @_;

    File::Path::remove_tree("$ROOT/services");
    unlink("$ROOT/started.log");
    make_path("$ROOT/services");
    write_text("$ROOT/services/$_", "$states->{$_}\n") for keys %$states;
    write_text("$ROOT/reload-ends", join(' ', @ending));
}

subtest 'a daemon of PVE that ends in the reload after an install is started again' => sub {
    my $package = "Package: abr-pve-backup\nArchitecture: amd64\nVersion: 0.1.7\n";
    my %running = map { $_ => 'active' } qw(pvedaemon pvestatd pveproxy spiceproxy pvescheduler);

    services(\%running);
    is_deeply(answer_of($package, 'install-package'), { installed => '0.1.7' }, 'nothing to say when all stay up');
    is(read_text("$ROOT/started.log"), undef, 'and nothing is started');

    services(\%running, 'pveproxy', 'pvestatd');
    is_deeply(answer_of($package, 'install-package'),
              { installed => '0.1.7', started_services => ['pvestatd', 'pveproxy'] },
              'the answer names the ones that ended');
    is(read_text("$ROOT/started.log"), "pvestatd\npveproxy\n", 'which were started, and no other');

    services({ %running, pveproxy => 'inactive', pvestatd => 'failed' }, 'pveproxy', 'pvestatd');
    is_deeply(answer_of($package, 'install-package'), { installed => '0.1.7' }, 'one that did not run before is left');
    is(read_text("$ROOT/started.log"), undef, 'as it was');

    services(\%running, 'pveproxy=deactivating');
    is_deeply(answer_of($package, 'install-package')->{started_services}, ['pveproxy'],
              'one that is still ending, as its old workers run, is started too');

    services({ %running, pveproxy => 'reloading' }, 'pveproxy');
    is_deeply(answer_of($package, 'install-package')->{started_services}, ['pveproxy'],
              'one that was being reloaded when the install began ran before');

    services(\%running, 'pveproxy', 'pvescheduler');
    write_text("$ROOT/services/pveproxy.broken", '');
    is_deeply(answer_of($package, 'install-package'),
              { installed => '0.1.7', started_services => ['pvescheduler'], stopped_services => ['pveproxy'] },
              'one that does not start again is named as stopped');

    services(\%running, 'pveproxy');
    is((helper("${package}FAIL\n", 'install-package'))[0], 1, 'an install that fails');
    is(read_text("$ROOT/started.log"), "pveproxy\n", 'has it started again too');

    services(\%running, 'pveproxy');
    is_deeply(answer_of(undef, 'remove-package'),
              { removed => JSON::PP::true, dependencies => [], started_services => ['pveproxy'] },
              'and so has the removal of the package');

    services({});
    answer_of($package, 'install-package');
};

subtest 'the package a failed setup installed goes with what only it needed' => sub {
    my $kernel = "proxmox-kernel-6.14.8-2-pve-signed\n";
    write_text("$ROOT/unneeded", $kernel);
    write_text("$ROOT/brought-in", "nbdkit\nnbd-client\n");
    write_text("$ROOT/etc/pve/storage.cfg", "dir: local\n\tpath /var/lib/vz\n\nabr: abr\n\tcontent backup\n");
    my ($code, $stdout, $stderr) = helper(undef, 'remove-package');
    is($code, 2, 'refused while the cluster has a storage of type abr');
    like($stderr, qr/has a storage of type abr in \/etc\/pve\/storage\.cfg/, 'which it says');
    is(read_text("$ROOT/installed"), "0.1.7\n", 'and the package stays');

    write_text("$ROOT/etc/pve/storage.cfg", "dir: local\n\tpath /var/lib/vz\n");
    unlink("$ROOT/apt.log");
    is_deeply(answer_of(undef, 'remove-package'),
              { removed => JSON::PP::true, dependencies => ['nbdkit', 'nbd-client'] },
              'removed with the dependencies its removal left unneeded');
    ok(!-e "$ROOT/installed", 'the package is gone');
    is(read_text("$ROOT/unneeded"), $kernel, 'a package unneeded before stays');
    is(read_text("$ROOT/apt.log"),
       "apt-get -s -q autoremove\n"
       . "apt-get -y -q -o DPkg::Lock::Timeout=60 purge abr-pve-backup\n"
       . "apt-get -s -q autoremove\n"
       . "apt-get -y -q -o DPkg::Lock::Timeout=60 purge nbdkit nbd-client\n",
       'purged with apt-get, which waits a minute for dpkg\'s lock, and the dependencies purged too');
    is_deeply(answer_of(undef, 'remove-package'), { removed => JSON::PP::false, dependencies => [] },
              'a node without the package has nothing to remove');

    write_text("$ROOT/installed", "0.1.7\n");
    write_text("$ROOT/state", "install reinstreq half-configured");
    unlink("$ROOT/brought-in");
    is_deeply(answer_of(undef, 'remove-package'), { removed => JSON::PP::true, dependencies => [] },
              'a package an install left half done is removed too');

    write_text("$ROOT/installed", "0.1.7\n");
    write_text("$ROOT/state", "deinstall ok config-files");
    is_deeply(answer_of(undef, 'remove-package'), { removed => JSON::PP::false, dependencies => [] },
              'one removed already, with its configuration files left, is not');
    unlink("$ROOT/state");

    write_text("$ROOT/apt-fails", "E: Could not get lock /var/lib/dpkg/lock-frontend. It is held by process 4242\n");
    ($code, $stdout, $stderr) = helper(undef, 'remove-package');
    is($code, 1, 'apt-get failing');
    like($stderr, qr/E: Could not get lock .*\n.*could not remove abr-pve-backup \(exit code 100\)\n\z/,
         'says so after apt\'s own lines');
    is(read_text("$ROOT/installed"), "0.1.7\n", 'and the package stays');
    is((helper(undef, 'remove-package', 'abr-pve-backup'))[0], 2, 'remove-package takes no argument');
    unlink("$ROOT/apt-fails", "$ROOT/unneeded", "$ROOT/etc/pve/storage.cfg");
};

subtest 'the node and the cluster' => sub {
    write_text("$ROOT/sys/module/nbd/parameters/nbds_max", "64\n");
    write_text("$ROOT/sys/block/nbd0/pid", "123\n");
    make_path("$ROOT/sys/block/nbd1");
    is_deeply(answer_of(undef, 'nbd-devices'), { devices => 64, in_use => 1 }, 'NBD devices');

    write_text("$ROOT/etc/pve/.members", encode_json({ nodelist => { node1 => {}, node2 => {}, 'x/../y' => {} } }));
    write_text("$ROOT/etc/pve/nodes/node1/ssh_known_hosts", "node1 ssh-ed25519 AAAA1\n");
    write_text("$ROOT/etc/pve/nodes/node1/pveproxy-ssl.pem", "CERT1\n");
    write_text("$ROOT/etc/pve/pve-root-ca.pem", "CA\n");
    write_text("$ROOT/etc/ssh/ssh_host_ed25519_key.pub", "ssh-ed25519 AAAAH root\@node1\n");
    write_text("$ROOT/etc/ssh/ssh_host_ed25519_key", "PRIVATE\n");
    my $info = answer_of(undef, 'cluster-info');
    is_deeply([sort keys %{ $info->{nodes} }], ['node1', 'node2'], 'the members with valid names');
    is_deeply($info->{nodes}->{node1}, { ssh_known_hosts => "node1 ssh-ed25519 AAAA1\n", pveproxy_ssl_pem => "CERT1\n" },
              'each one\'s host keys and certificate');
    is_deeply($info->{nodes}->{node2}, { ssh_known_hosts => undef, pveproxy_ssl_pem => undef }, 'or none');
    is($info->{root_ca}, "CA\n", 'the root CA');
    is($info->{host_keys}, "ssh-ed25519 AAAAH root\@node1\n", 'this node\'s public host keys, not its private ones');

    # A node outside a cluster has no list of members, only its own name.
    write_text("$ROOT/etc/pve/.members", encode_json({ nodename => 'node1', version => 0 }));
    $info = answer_of(undef, 'cluster-info');
    is_deeply($info->{nodes}, { node1 => { ssh_known_hosts => "node1 ssh-ed25519 AAAA1\n", pveproxy_ssl_pem => "CERT1\n" } },
              'a node that is not in a cluster is the only member, with its host keys and certificate');
    write_text("$ROOT/etc/pve/.members", encode_json({ nodename => 'node1', nodelist => { node2 => {} } }));
    is_deeply([keys %{ answer_of(undef, 'cluster-info')->{nodes} }], ['node2'], 'a list of members counts alone');
    write_text("$ROOT/etc/pve/.members", encode_json({ nodename => 'x/../y', version => 0 }));
    is_deeply(answer_of(undef, 'cluster-info')->{nodes}, {}, 'a name that is no node name gives no member');
};

subtest 'the run files of a backup server with a storage of its own' => sub {
    write_text("$ROOT/run/abr/backup-9002-abr-inv1.result.json", '{"status":"ok"}');
    is((helper(undef, 'get-result', 'backup-9002-abr-inv1.result.json'))[1], '{"status":"ok"}',
       'carry the storage after the VM');
    is_deeply(answer_of(undef, 'remove-run', 'restore-9002-1795467995-abr-inv1'), { removed => [] },
              'and after the restore point');
    is((helper(undef, 'remove-run', 'backup-9002-local'))[0], 2, 'a storage of another name is refused');
    is((helper(undef, 'remove-run', 'backup-9002-abr-'))[0], 2, 'and a storage without its ID');
    is_deeply(answer_of(undef, 'remove-run', 'backup-9002-abr-inv1'),
              { removed => ['backup-9002-abr-inv1.result.json'] }, 'removed by that name');
};

subtest 'the storage of a backup server' => sub {
    unlink("$ROOT/pvesm.log");
    write_text("$ROOT/storages.json",
               encode_json([{ storage => 'abr', type => 'abr' }, { storage => 'local', type => 'dir' }]));
    is_deeply(answer_of(undef, 'ensure-storage', 'abr-inv1'), { storage => 'abr-inv1', added => JSON::PP::true },
              'is added when the cluster lacks it');
    is(read_text("$ROOT/pvesm.log"), "add abr abr-inv1 --content backup --prune-backups keep-all=1\n",
       'for backups, as a setup adds it');
    write_text("$ROOT/storages.json", encode_json([{ storage => 'abr-inv1', type => 'abr' }]));
    is_deeply(answer_of(undef, 'ensure-storage', 'abr-inv1'), { storage => 'abr-inv1', added => JSON::PP::false },
              'and left as it is when there');
    is_deeply(answer_of(undef, 'remove-storage', 'abr-inv1'), { removed => JSON::PP::true }, 'is removed');
    is(read_text("$ROOT/pvesm.log"),
       "add abr abr-inv1 --content backup --prune-backups keep-all=1\nremove abr-inv1\n", 'with pvesm');
    is_deeply(answer_of(undef, 'remove-storage', 'abr-inv2'), { removed => JSON::PP::false },
              'none of another server');
    write_text("$ROOT/storages.json", encode_json([{ storage => 'abr-inv1', type => 'dir' }]));
    is((helper(undef, 'ensure-storage', 'abr-inv1'))[0], 2, 'a storage of that name of another type is refused');
    is((helper(undef, 'remove-storage', 'abr-inv1'))[0], 2, 'and not removed');
    is((helper(undef, 'ensure-storage', 'abr'))[0], 2, 'the shared storage is not a server\'s own');
    is((helper(undef, 'remove-storage', 'abr'))[0], 2, 'and goes only with the package');
    is((helper(undef, 'ensure-storage', 'local'))[0], 2, 'nor is a storage of any other name');
    unlink("$ROOT/storages.json", "$ROOT/pvesm.log");
};

subtest 'tokens and keys of an inventory' => sub {
    write_text("$ROOT/tokens.json", encode_json([{ tokenid => 'altastor-inv1' }, { tokenid => 'other' }]));
    is_deeply(answer_of(undef, 'remove-token', 'inv-1'), { removed => JSON::PP::true }, 'the token removed');
    is(read_text("$ROOT/pveum.log"), "removed abr\@pve altastor-inv1\n", 'with pveum');
    is_deeply(answer_of(undef, 'remove-token', 'inv2'), { removed => JSON::PP::false }, 'none for another inventory');
    is((helper(undef, 'remove-token', '../x'))[0], 2, 'an invalid inventory is refused');

    my $other = "ssh-rsa AAAAOTHER admin\@desk\n";
    write_text("$ROOT/etc/pve/priv/authorized_keys",
               $other . "from=\"192.0.2.10\",restrict ssh-ed25519 AAAAK altastor-inventory:inv-1\n");
    is_deeply(answer_of(undef, 'remove-key', 'inv-1'), { removed => JSON::PP::true }, 'the key removed');
    is(read_text("$ROOT/etc/pve/priv/authorized_keys"), $other, 'every other line kept');
    is_deeply(answer_of(undef, 'remove-key', 'inv-1'), { removed => JSON::PP::false }, 'gone already');
};

subtest 'updating the helper' => sub {
    my $source = read_text($HELPER);
    write_text("$ROOT/etc/pve/priv/abr-node-helper", $source);
    (my $newer = $source) =~ s/^our \$VERSION = '[^']+';/our \$VERSION = '9.9.9';/m;
    is_deeply(answer_of($newer, 'update-helper'), { helper => '9.9.9' }, 'a newer helper');
    is(read_text("$ROOT/etc/pve/priv/abr-node-helper"), $newer, 'in place');
    is(read_text("$ROOT/etc/pve/priv/abr-node-helper.previous"), $source, 'the old one kept');

    (my $broken = $source) =~ s/^sub answer \{/sub answer {{/m;
    for my $case ([$broken, 1, 'one that does not compile'], ["#!/bin/sh\necho\n", 2, 'not the helper']) {
        my ($code) = helper($case->[0], 'update-helper');
        is($code, $case->[1], "$case->[2] is not taken");
        is(read_text("$ROOT/etc/pve/priv/abr-node-helper"), $newer, 'and the helper stays');
    }
    ok(!-e "$ROOT/etc/pve/priv/abr-node-helper.candidate", 'no candidate left behind');
};

# ---- what a killed restore leaves -----------------------------------------------------------------------------------

# A process as /proc shows it under the scratch root.
sub fake_process {
    my ($pid, @arguments) = @_;
    write_text("$ROOT/proc/$pid/cmdline", join('', map { "$_\0" } @arguments));
}

sub restore_upid {
    my ($pid, $vmid, $type) = @_;
    return sprintf('UPID:%s:%08X:04B3AF5C:6AFF3AAC:%s:%d:%s:', $NODE, $pid, $type // 'qmrestore', $vmid, $USER);
}

subtest 'what a killed restore leaves is released once its task is gone' => sub {
    # nbd-client detaches by removing the device's pid from the scratch sysfs, except for a device listed in nbd-stuck,
    # and one listed in nbd-held, which a process keeps open; qm logs what it is asked and unlocks by dropping the
    # lock line.
    write_text("$ROOT/bin/nbd-client", <<'EOF', 0755);
#!/bin/sh
root=$(dirname "$0")/..
[ "$1" = -d ] || exit 2
name=${2#/dev/}
grep -qx "$name" "$root/nbd-stuck" 2>/dev/null && { echo "Error: Device busy" >&2; exit 1; }
grep -qx "$name" "$root/nbd-held" 2>/dev/null && exit 0
rm -f "$root/sys/block/$name/pid"
EOF
    write_text("$ROOT/bin/qm", <<'EOF', 0755);
#!/bin/sh
root=$(dirname "$0")/..
echo "qm $*" >> "$root/qm.log"
[ "$1" = unlock ] && sed -i '/^lock:/d' "$root/etc/pve/qemu-server/$2.conf"
exit 0
EOF
    write_text("$ROOT/nbd-stuck", "nbd4\n");
    write_text("$ROOT/nbd-held", "nbd6\n");

    my $base = 'restore-9003-1795468000';
    my $dead = restore_upid(0x3FFFFFF0, 9030);
    my $live = restore_upid(0x3FFFFFF1, 9031);
    fake_process(0x3FFFFFF1, "task $live");
    write_text("$ROOT/run/abr/$base.json", encode_json({ format => 'abr-pve-run', kind => 'restore',
                                                         target_vmid => 9030 }), 0600);

    # nbd0's nbdkit still runs, stuck on a repository that does not answer.
    my $socket = "$ROOT/run/abr/restore-1048560-drive-scsi0.sock";
    (my $pidfile = $socket) =~ s/\.sock$/.pid/;
    my $nbdkit = fork() // die "fork: $!";
    if (!$nbdkit) {
        exec('/bin/sleep', '30') or POSIX::_exit(127);
    }
    fake_process($nbdkit, 'nbdkit', '-f', '-r', '-U', $socket, '-P', $pidfile, '--exit-with-parent');
    write_text($socket, '');
    write_text($pidfile, "$nbdkit\n");

    # The devices: the task's own, one attached anew by someone else, one of a task that still runs, one of another
    # run, one that does not detach, one whose task was killed while nbd-client ran, and one a process holds open.
    my %devices = (
        nbd0 => [$base, $dead, 4100, 4100, $socket, $pidfile],
        nbd1 => [$base, $dead, 4101, 5001],
        nbd2 => [$base, $live, 4102, 4102],
        nbd3 => ['restore-9004-1795468000', restore_upid(0x3FFFFFF2, 9040), 4103, 4103],
        nbd4 => [$base, $dead, 4104, 4104],
        nbd5 => [$base, $dead, undef, 4105],
        nbd6 => [$base, $dead, 4106, 4106],
    );
    for my $name (sort keys %devices) {
        my ($run, $upid, $recorded, $attached, $nbd_socket, $nbd_pidfile) = @{ $devices{$name} };
        write_text("$ROOT/run/abr/nbd/$name.json", encode_json({
            device => "/dev/$name", run => $run, upid => $upid, nbd_pid => $recorded,
            socket => $nbd_socket // "$ROOT/run/abr/restore-1-drive-$name.sock",
            pidfile => $nbd_pidfile // "$ROOT/run/abr/restore-1-drive-$name.pid" }), 0600);
        write_text("$ROOT/sys/block/$name/pid", "$attached\n");
    }
    write_text("$ROOT/etc/pve/qemu-server/9030.conf", "lock: create\nmemory: 128\n[PENDING]\nmeta: uid=x\n");

    my $answer = answer_of(undef, 'clean-restore', $base);
    is_deeply($answer->{devices}->{released}, ['/dev/nbd0', '/dev/nbd5'],
              'the devices the task attached are released, also one it attached as it was killed');
    is_deeply($answer->{devices}->{kept}, {
        '/dev/nbd2' => "task $live still runs",
        '/dev/nbd4' => 'nbd-client -d failed with exit code 1',
        '/dev/nbd6' => 'a process still holds it open 1 s after nbd-client -d',
    }, 'one of a task that still runs, one that does not detach and one held open are kept, with the reason');
    ok(!-e "$ROOT/sys/block/nbd0/pid" && !-e "$ROOT/sys/block/nbd5/pid", 'detached');
    is(read_text("$ROOT/sys/block/nbd1/pid"), "5001\n", 'a device attached anew since is left alone');
    ok(!-e "$ROOT/run/abr/nbd/nbd1.json", 'and its old record goes');
    ok(-e "$ROOT/sys/block/nbd3/pid" && -e "$ROOT/run/abr/nbd/nbd3.json", 'another run\'s device is not touched');
    ok(!grep({ !-e "$ROOT/run/abr/nbd/$_.json" } qw(nbd2 nbd4 nbd6)), 'the kept devices keep their records');
    waitpid($nbdkit, 0);
    is($? & 127, 9, 'the nbdkit that still ran is killed');
    ok(!-e $socket && !-e $pidfile, 'and its socket and pidfile are gone');

    is_deeply($answer->{vm}, { vmid => '9030', lock => 'create', unlocked => JSON::PP::true, kept => undef },
              'the VM the task left locked is unlocked');
    is(read_text("$ROOT/qm.log"), "qm unlock 9030\n", 'with qm unlock');
    is(read_text("$ROOT/etc/pve/qemu-server/9030.conf"), "memory: 128\n[PENDING]\nmeta: uid=x\n", 'the lock is gone');

    unlink("$ROOT/qm.log");
    write_text("$ROOT/etc/pve/qemu-server/9030.conf", "lock: create\nmemory: 128\n");
    my $other = restore_upid(0x3FFFFFF3, 9030, 'qmdestroy');
    fake_process(0x3FFFFFF3, "task $other");
    $answer = answer_of(undef, 'clean-restore', $base);
    is($answer->{vm}->{kept}, "task $other still works on it", 'a VM another task works on keeps its lock');
    unlink("$ROOT/proc/" . 0x3FFFFFF3 . "/cmdline");
    write_text("$ROOT/etc/pve/qemu-server/9030.conf", "lock: backup\nmemory: 128\n");
    $answer = answer_of(undef, 'clean-restore', $base);
    is($answer->{vm}->{kept}, 'a restore leaves the lock create only, not backup', 'so does one locked otherwise');
    ok(!-e "$ROOT/qm.log", 'and qm is not asked');

    # Once the provider has removed the run file, the result file names the VM.
    unlink("$ROOT/run/abr/$base.json");
    write_text("$ROOT/run/abr/$base.result.json", encode_json({ format => 'abr-pve-result', target_vmid => 9030 }));
    write_text("$ROOT/etc/pve/qemu-server/9030.conf", "lock: create\nmemory: 128\n");
    is(answer_of(undef, 'clean-restore', $base)->{vm}->{unlocked}, JSON::PP::true, 'by the result file');
    unlink("$ROOT/run/abr/$base.result.json");
    is(answer_of(undef, 'clean-restore', $base)->{vm}, undef, 'and without either no VM is named');

    for my $name ('backup-9003', '../restore-9003-1795468000', 'restore-9003') {
        is((helper(undef, 'clean-restore', $name))[0], 2, "$name is refused");
    }
};

# ---- what a killed backup leaves ------------------------------------------------------------------------------------

subtest 'what a killed backup leaves is repaired once no task works on the VM' => sub {
    for my $request (['restore-9003-1795468000'], ['backup-9003', 'thaw'], ['backup-9003', 'freeze', 'x'],
                     ['../backup-9003']) {
        is((helper(undef, 'clean-backup', @$request))[0], 2, "refused: clean-backup @$request");
    }
    my ($code, undef, $stderr) = helper(undef, 'clean-backup', 'backup-9003');
    is($code, 2, 'refused without a run or result file');
    like($stderr, qr/no run or result file of backup-9003 that names its storage/, 'which names the storage');

    write_text("$ROOT/run/abr/backup-9003.json", encode_json({ format => 'abr-pve-run', kind => 'backup',
        storage => 'abr', vmid => 9003, options => { fleecing_storage => 'local-lvm' } }), 0600);
    my $task = restore_upid(0x3FFFFFF4, 9003, 'vzdump');
    fake_process(0x3FFFFFF4, "task $task");
    is_deeply(answer_of(undef, 'clean-backup', 'backup-9003', 'freeze'),
              { vmid => 9003, lock => undef, done => [], left => ["task $task still runs and may work on VM 9003"] },
              'a VM a task works on is left alone');
    unlink("$ROOT/proc/" . 0x3FFFFFF4 . "/cmdline");
    my $all = sprintf('UPID:%s:%08X:04B3AF5C:6AFF3AAC:vzdump::root@pam:', $NODE, 0x3FFFFFF5);
    fake_process(0x3FFFFFF5, "task $all");
    is_deeply(answer_of(undef, 'clean-backup', 'backup-9003')->{left}, ["task $all still runs and may work on VM 9003"],
              'and so is one while a vzdump task of several VMs runs, which may back it up');
    unlink("$ROOT/proc/" . 0x3FFFFFF5 . "/cmdline");

    # The repair is the package's: with its stand-ins, which know no VM, the helper runs it and reports its error.
    local @PERL_OPTIONS = map { '-I' . ($FindBin::Bin =~ m/^(.*)$/)[0] . "/$_" } ('../src', 'lib');
    ($code, undef, $stderr) = helper(undef, 'clean-backup', 'backup-9003', 'freeze');
    is($code, 1, 'once no task works on the VM, the repair runs');
    like($stderr, qr/repairing VM 9003 failed: configuration file '\/etc\/pve\/qemu-server\/9003.conf' does not exist/,
         'and its error is the answer');
    unlink("$ROOT/run/abr/backup-9003.json");
};

# ---- the secrets of a run -------------------------------------------------------------------------------------------

my $RUN_ID = 'run-0001';
my $SECRETS = { key => 'the-key', secret_key => 'the-secret' };

sub upid_name {
    my ($node, $type, $vmid, $user) = @_;
    return "task UPID:$node:0014A3F2:04B3AF5C:6AFF3AAC:$type:$vmid:$user:";
}

# Asks for the secrets as a process named like a PVE task; returns what came back.
sub ask {
    my ($name, $run_id, $path) = @_;

    pipe(my $reader, my $writer) or die "pipe: $!";
    my $pid = fork() // die "fork: $!";
    if ($pid == 0) {
        close($reader);
        $0 = $name;
        my $socket = IO::Socket::UNIX->new(Type => SOCK_STREAM, Peer => $path // "$ROOT/run/abr/backup-9002.secrets");
        my $reply = '';
        if ($socket) {
            print {$socket} "$run_id\n";
            $reply = do { local $/; <$socket> } // '';
        }
        print {$writer} $reply;
        close($writer);
        POSIX::_exit(0);
    }
    close($writer);
    my $reply = do { local $/; <$reader> } // '';
    waitpid($pid, 0);
    return $reply;
}

sub start_hand_off {
    my $expires = POSIX::strftime('%Y-%m-%dT%H:%M:%SZ', gmtime(time() + 60));
    write_text("$ROOT/run/abr/backup-9002.json", encode_json({
        format => 'abr-pve-run', version => 1, kind => 'backup', run_id => $RUN_ID, vmid => 9002,
        task_user => $USER, expires => $expires,
    }), 0600);
    my $error = gensym;
    my $pid = open3(my $in, my $out, $error, '/usr/bin/perl', '-T', $HELPER, 'hand-secrets', 'backup-9002');
    $in->autoflush(1);
    print {$in} encode_json($SECRETS), "\n";
    my $ready = <$out>;
    return ($pid, $in, $out, $ready);
}

subtest 'secrets go to the task the run names, once' => sub {
    my ($pid, $in, $out, $ready) = start_hand_off();
    is_deeply(decode_json($ready // '{}'), { state => 'ready' }, 'ready');
    ok(-S "$ROOT/run/abr/backup-9002.secrets", 'on a socket next to the run file');

    is(ask(upid_name('other', 'vzdump', 9002, $USER), $RUN_ID), '', 'not to a task of another node');
    is(ask(upid_name($NODE, 'vzdump', 9003, $USER), $RUN_ID), '', 'nor of another VM');
    is(ask(upid_name($NODE, 'qmrestore', 9002, $USER), $RUN_ID), '', 'nor of another kind');
    is(ask(upid_name($NODE, 'vzdump', 9002, 'root@pam'), $RUN_ID), '', 'nor of another user');
    is(ask('perl', $RUN_ID), '', 'nor to a process that is no task');
    is(ask(upid_name($NODE, 'vzdump', 9002, $USER), 'run-0002'), '', 'nor for another run');

    my $reply = eval { decode_json(ask(upid_name($NODE, 'vzdump', 9002, $USER), $RUN_ID)) } // {};
    is_deeply($reply, { run_id => $RUN_ID, secrets => $SECRETS }, 'to the task');
    is_deeply(decode_json(<$out> // '{}'), { state => 'handed' }, 'which the helper says');
    waitpid($pid, 0);
    is($? >> 8, 0, 'and ends');
    ok(!-e "$ROOT/run/abr/backup-9002.secrets", 'taking the socket with it');
};

subtest 'a restore\'s secrets go to the task of its target VM' => sub {
    my $expires = POSIX::strftime('%Y-%m-%dT%H:%M:%SZ', gmtime(time() + 60));
    write_text("$ROOT/run/abr/restore-9002-1795467995.json", encode_json({
        format => 'abr-pve-run', version => 1, kind => 'restore', run_id => $RUN_ID, target_vmid => 9020,
        archive => 'backup/9002/qemu-1795467995', task_user => $USER, expires => $expires,
    }), 0600);
    my $error = gensym;
    my $pid = open3(my $in, my $out, $error, '/usr/bin/perl', '-T', $HELPER, 'hand-secrets', 'restore-9002-1795467995');
    $in->autoflush(1);
    print {$in} encode_json($SECRETS), "\n";
    is_deeply(decode_json(<$out> // '{}'), { state => 'ready' }, 'ready');
    my $socket = "$ROOT/run/abr/restore-9002-1795467995.secrets";
    is(ask(upid_name($NODE, 'qmrestore', 9002, $USER), $RUN_ID, $socket), '', 'not to a restore of the source VM');
    my $reply = eval { decode_json(ask(upid_name($NODE, 'qmrestore', 9020, $USER), $RUN_ID, $socket)) } // {};
    is_deeply($reply, { run_id => $RUN_ID, secrets => $SECRETS }, 'to the restore of the target VM');
    waitpid($pid, 0);
    is($? >> 8, 0, 'handed');
};

# The run's task as the helper finds it in /proc, or no longer.
sub run_task {
    my ($runs) = @_;

    my $name = "$ROOT/proc/1352690/cmdline";
    return write_text($name, upid_name($NODE, 'vzdump', 9002, $USER) . "\0") if $runs;
    unlink($name);
}

# Waits for a helper to end, at most 10 seconds; returns its exit code, or undef when it still runs.
sub exit_code {
    my ($pid) = @_;

    for (1 .. 100) {
        return $? >> 8 if waitpid($pid, POSIX::WNOHANG()) == $pid;
        Time::HiRes::sleep(0.1);
    }
    kill('KILL', $pid);
    waitpid($pid, 0);
    return undef;
}

my $SOCKET = "$ROOT/run/abr/backup-9002.secrets";

subtest 'the run\'s task gets its secrets also while abr-core is gone' => sub {
    my ($pid, $in, $out) = start_hand_off();
    run_task(1);
    # A backup server that stops closes its end of both.
    close($in);
    close($out);
    sleep(4);
    ok(-S $SOCKET, 'the offer stands while the task waits for the node\'s lock');
    is(ask(upid_name($NODE, 'vzdump', 9003, $USER), $RUN_ID), '', 'for no other task');
    my $reply = eval { decode_json(ask(upid_name($NODE, 'vzdump', 9002, $USER), $RUN_ID)) } // {};
    is_deeply($reply, { run_id => $RUN_ID, secrets => $SECRETS }, 'and the task gets the secrets');
    ok(defined(exit_code($pid)), 'the helper ends');
    ok(!-e $SOCKET, 'taking the socket with it');
    run_task(0);
};

subtest 'without abr-core, the secrets go away with the task' => sub {
    my ($pid, $in, $out) = start_hand_off();
    run_task(1);
    close($in);
    sleep(4);
    ok(-S $SOCKET, 'kept for the task');
    run_task(0);
    is_deeply(decode_json(<$out> // '{}'), { state => 'gone' }, 'gone once the task has ended');
    is(exit_code($pid), 3, 'with exit code 3');
    ok(!-e $SOCKET, 'and no socket left');
};

subtest 'without abr-core and a task, the secrets go away' => sub {
    my ($pid, $in, $out) = start_hand_off();
    close($in);
    is_deeply(decode_json(<$out> // '{}'), { state => 'gone' }, 'gone when no task starts');
    is(exit_code($pid), 3, 'with exit code 3');
    ok(!-e $SOCKET, 'and no socket left');
};

subtest 'the secrets go away with the run file' => sub {
    my ($pid, $in, $out) = start_hand_off();
    run_task(1);
    is((helper(undef, 'remove-run', 'backup-9002'))[0], 0, 'abr-core removes the run');
    is_deeply(decode_json(<$out> // '{}'), { state => 'gone' }, 'gone, whether or not a task still runs');
    is(exit_code($pid), 3, 'with exit code 3');
    ok(!-e $SOCKET, 'and no socket left');
    run_task(0);
};

subtest 'a new offer takes the place of an earlier one' => sub {
    my ($first, $first_in, $first_out) = start_hand_off();
    run_task(1);
    my ($second, $second_in, $second_out) = start_hand_off();
    is_deeply(decode_json(<$first_out> // '{}'), { state => 'gone' }, 'the earlier one ends');
    is(exit_code($first), 3, 'with exit code 3');
    ok(-S $SOCKET, 'and leaves the socket of the new one');
    my $reply = eval { decode_json(ask(upid_name($NODE, 'vzdump', 9002, $USER), $RUN_ID)) } // {};
    is_deeply($reply, { run_id => $RUN_ID, secrets => $SECRETS }, 'which the task takes the secrets from');
    is(exit_code($second), 0, 'handed');
    run_task(0);
};

subtest 'the provider takes the secrets of a run file that leaves them out' => sub {
    require PVE::BackupProvider::Plugin::Abr::RunFile;
    no warnings 'once';
    local $PVE::BackupProvider::Plugin::Abr::RunFile::OWNER_UID = $<;
    my $examples = ($FindBin::Bin =~ m/^(.*)$/)[0] . '/../formats/examples';
    my $run = decode_json(read_text("$examples/backup-9002.json"));
    delete $run->{secrets};
    $run->{run_id} = $RUN_ID;
    $run->{task_user} = $USER;
    $run->{expires} = POSIX::strftime('%Y-%m-%dT%H:%M:%SZ', gmtime(time() + 60));
    my $file = "$ROOT/run/abr/backup-9002.json";
    write_text($file, encode_json($run), 0600);

    my $error = gensym;
    my $pid = open3(my $in, my $out, $error, '/usr/bin/perl', '-T', $HELPER, 'hand-secrets', 'backup-9002');
    $in->autoflush(1);
    my $smb = { key => 'the-key', smb_password => 'the-password' };
    print {$in} encode_json($smb), "\n";
    <$out>;

    local $0 = upid_name($NODE, 'vzdump', 9002, $USER);
    my $loaded = PVE::BackupProvider::Plugin::Abr::RunFile::load_run($file, 'backup', 'abr');
    is_deeply($loaded->{secrets}, { %$smb, secret_key => undef }, 'from the helper');
    is_deeply(decode_json(<$out> // '{}'), { state => 'handed' }, 'once');
    waitpid($pid, 0);

    # qemu-server reads a restore file in two provider objects of one task.
    my $again = PVE::BackupProvider::Plugin::Abr::RunFile::load_run($file, 'backup', 'abr');
    is_deeply($again->{secrets}, $loaded->{secrets}, 'the task reads the run file again and keeps them');

    pipe(my $reader, my $writer) or die "pipe: $!";
    my $child = fork() // die "fork: $!";
    if ($child == 0) {
        close($reader);
        eval { PVE::BackupProvider::Plugin::Abr::RunFile::load_run($file, 'backup', 'abr') };
        print {$writer} $@;
        close($writer);
        POSIX::_exit(0);
    }
    close($writer);
    my $refusal = do { local $/; <$reader> } // '';
    waitpid($child, 0);
    like($refusal, qr/^the secrets of run \Q$RUN_ID\E are not on offer/, 'but a child of the task does not');
};

subtest 'hand-off refusals' => sub {
    unlink("$ROOT/run/abr/backup-9002.json");
    is((helper(encode_json($SECRETS) . "\n", 'hand-secrets', 'backup-9002'))[0], 2, 'no run file');
    write_text("$ROOT/run/abr/backup-9002.json", encode_json({
        format => 'abr-pve-run', kind => 'backup', run_id => $RUN_ID, vmid => 9002, task_user => $USER,
        expires => '2099-01-01T00:00:00Z' }), 0600);
    is((helper(encode_json({ password => 'x' }) . "\n", 'hand-secrets', 'backup-9002'))[0], 2, 'an unknown secret');
    is((helper(encode_json({ key => "a\nb" }) . "\n", 'hand-secrets', 'backup-9002'))[0], 2, 'a broken value');
    is((helper(encode_json($SECRETS), 'hand-secrets', 'backup-9002'))[0], 2, 'secrets without their line end');
};

# ---- the repository of a run ----------------------------------------------------------------------------------------

# A request to check a repository, as one JSON line.
sub check_request {
    my ($repository, $secrets) = @_;
    return encode_json({ repository => $repository, secrets => $secrets }) . "\n";
}

subtest 'a repository is checked with its secrets' => sub {
    my $s3 = { mode => 's3', folder => 'abr-backups', path => 'job/9004/session',
               s3 => { endpoint => 'http://s3.example.com:9000', access_key => 'ACCESS' } };
    is((helper(check_request($s3, {}), 'check-repository', 'backup-9004'))[0], 2, 'refused with an argument');
    is((helper(encode_json({ secrets => {} }) . "\n", 'check-repository'))[0], 2, 'refused without a repository');
    is((helper(check_request($s3, { password => 'x' }), 'check-repository'))[0], 2, 'refused with an unknown secret');
    is((helper(check_request($s3, {}) =~ s/\n$//r, 'check-repository'))[0], 2, 'refused without the line end');

    # The check is the package's: its modules, its abr-nbd-tool, and stand-ins for unshare and mount.
    local @PERL_OPTIONS = map { '-I' . ($FindBin::Bin =~ m/^(.*)$/)[0] . "/$_" } ('../src', 'lib');
    local $ENV{ABR_TEST_DIR} = "$ROOT/tool";
    make_path("$ROOT/tool", "$ROOT/usr/lib/abr");
    symlink(($FindBin::Bin =~ m/^(.*)$/)[0] . '/bin/abr-nbd-tool', "$ROOT/usr/lib/abr/abr-nbd-tool");
    write_text("$ROOT/bin/unshare", "#!/bin/sh\nshift 2\nexec \"\$@\"\n", 0755);
    write_text("$ROOT/bin/mount", <<'EOF', 0755);
#!/bin/sh
eval "cat <&$PASSWD_FD" > "$ABR_TEST_DIR/mount-password"
case $3 in *unreachable*)
    printf 'mount error(115): could not connect to 192.0.2.7Unable to find suitable address.\n' >&2
    exit 1 ;;
esac
EOF

    is_deeply(answer_of(check_request($s3, { secret_key => 'the-secret' }), 'check-repository'),
              { reachable => JSON::PP::true }, 'an S3 bucket the node reaches');
    is(read_text("$ROOT/tool/keys-info"), "access-key\nsecret-key\n", 'abr-nbd-tool got the S3 credentials');

    my $answer = answer_of(check_request({ %$s3, folder => 'unreachable-bucket' }, { secret_key => 'the-secret' }),
                           'check-repository');
    is($answer->{reachable}, JSON::PP::false, 'one it cannot reach');
    like($answer->{reason}, qr/^S3 bucket 'unreachable-bucket' is not accessible at endpoint .*; failed to initialize/,
         'and why, in the words of a backup');

    my $smb = { mode => 'file', folder => 'abr/job/9004', path => 'session',
                smb => { share => '//unreachable.example.com/share', username => 'backup' } };
    is_deeply(answer_of(check_request($smb, { smb_password => 'the-password' }), 'check-repository'),
              { reachable => JSON::PP::false, reason => 'mounting //unreachable.example.com/share failed: '
                . 'mount error(115): could not connect to 192.0.2.7; Unable to find suitable address.' },
              'a share the node cannot mount');
    is(read_text("$ROOT/tool/mount-password"), 'the-password', 'which mount tried with the password given');

    my ($code, undef, $stderr) = helper(check_request({ %$s3, folder => 'Not A Bucket' }, {}), 'check-repository');
    is($code, 1, 'a repository that does not pass the provider\'s checks fails');
    like($stderr, qr/checking the repository failed: repository.folder has an invalid value/, 'and says why');
};

done_testing();
