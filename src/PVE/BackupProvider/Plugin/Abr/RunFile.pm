# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)

package PVE::BackupProvider::Plugin::Abr::RunFile;

# Run and result files, version 1: what abr-core hands the provider for one backup or restore, and what the provider
# reports back. The schemas these checks follow are in formats/ of the repository.
#
# pvedaemon runs the provider with Perl's taint checks, so every value of a run file passes a pattern of the schema
# before the provider uses it, and the capture is the untainted value. Secrets never appear in an error message.
#
# abr-core leaves the secrets out of the run file: abr-node-helper keeps them in memory on a socket next to it and hands
# them once to the task the run file names. A run file that holds them itself is read as it is.

use strict;
use warnings;

use Exporter qw(import);
use Fcntl qw(S_ISREG);
use IO::Select;
use IO::Socket::UNIX;
use JSON::PP;
use Socket qw(SOCK_STREAM);
use POSIX qw(strftime);
use Time::Local qw(timegm);

our @EXPORT_OK = qw(load_run load_repository write_result current_task now);

# The owner a run file must have. Tests run as another user and change it.
our $OWNER_UID = 0;

# A run file is small; this bounds what a broken one costs to read.
my $MAX_SIZE = 4 * 1024 * 1024;

# How long the provider waits for abr-node-helper to hand over a run's secrets.
our $SECRETS_TIMEOUT = 30;

my $SEGMENT = '[A-Za-z0-9_][A-Za-z0-9_ .@+=,~-]*';
my $NAME = '[A-Za-z0-9][A-Za-z0-9_.-]{0,127}';

our %PATTERN = (
    run_id => qr/^([A-Za-z0-9][A-Za-z0-9_-]{0,63})$/,
    timestamp => qr/^([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)$/,
    task_user => qr/^([A-Za-z0-9_][A-Za-z0-9_.-]*\@[A-Za-z0-9_][A-Za-z0-9_.-]*(?:![A-Za-z][A-Za-z0-9_.-]*)?)$/,
    storage => qr/^([a-z][a-z0-9_.-]*[a-z0-9])$/,
    vmid => qr/^([1-9][0-9]{2,8})$/,
    device => qr/^(drive-[a-z]+[0-9]+(?:-backup)?)$/,
    name => qr/^($NAME)$/,
    chain_name => qr/^($NAME(?:\/$NAME){0,7})$/,
    index_digest => qr/^([0-9a-f]{64})$/,
    archive => qr/^(backup\/[0-9]{3,9}\/qemu-[0-9]{1,12})$/,
    mode => qr/^(file|s3)$/,
    relative => qr/^((?:$SEGMENT(?:\/$SEGMENT)*)?)$/,
    absolute => qr/^(\/$SEGMENT(?:\/$SEGMENT)*)$/,
    bucket => qr/^([a-z0-9][a-z0-9.-]{1,61}[a-z0-9])$/,
    endpoint => qr/^(https?:\/\/(?:[A-Za-z0-9.-]+|\[[0-9A-Fa-f:.]+\])(?::[0-9]{1,5})?(?:\/[A-Za-z0-9_.~\/-]*)?)$/,
    region => qr/^([a-z0-9-]{1,64})$/,
    access_key => qr/^([A-Za-z0-9_+\/=.-]{1,256})$/,
    share => qr/^(\/\/(?:[A-Za-z0-9.-]+|\[[0-9A-Fa-f:.]+\])\/[A-Za-z0-9_][A-Za-z0-9_ .\$-]*)$/,
    username => qr/^([A-Za-z0-9_][A-Za-z0-9_ .\@\$-]{0,255})$/,
    domain => qr/^([A-Za-z0-9_][A-Za-z0-9_.-]{0,254})$/,
    smb_version => qr/^(2\.1|3|3\.0|3\.0\.2|3\.1\.1|default)$/,
    bitmap => qr/^(use|new|none)$/,
    immutability => qr/^(governance|compliance)$/,
    integer => qr/^(0|[1-9][0-9]{0,17})$/,
    secret => qr/^([^\x00-\x1f\x7f]{1,4096})$/,
    config => qr/^(.{0,1048576})$/s,
);

# The value at a dotted path, or undef where the path ends early.
sub lookup {
    my ($data, $path) = @_;

    my $value = $data;
    for my $key (split(/\./, $path)) {
        $value = ref($value) eq 'HASH' ? $value->{$key} : undef;
    }
    return $value;
}

# One value, checked against its pattern and returned untainted.
sub value {
    my ($data, $path, $pattern, $optional) = @_;

    my $value = lookup($data, $path);
    if (!defined($value)) {
        return undef if $optional;
        die "run file: $path is missing\n";
    }
    die "run file: $path must be a single value\n" if ref($value);
    my ($clean) = "$value" =~ $PATTERN{$pattern} or die "run file: $path has an invalid value\n";
    return $clean;
}

# A whole number within bounds; either bound may be undef.
sub integer {
    my ($data, $path, $min, $max, $optional) = @_;

    my $value = value($data, $path, 'integer', $optional) // return undef;
    die "run file: $path is out of range\n" if (defined($min) && $value < $min) || (defined($max) && $value > $max);
    return 0 + $value;
}

# A JSON boolean, or the default when it is not there.
sub flag {
    my ($data, $path, $default) = @_;

    my $value = lookup($data, $path);
    return $default if !defined($value);
    die "run file: $path must be true or false\n" if !JSON::PP::is_bool($value);
    return $value ? 1 : 0;
}

sub now {
    return strftime('%Y-%m-%dT%H:%M:%SZ', gmtime());
}

sub epoch {
    my ($timestamp) = @_;

    my ($year, $month, $day, $hour, $minute, $second) = $timestamp =~ m/(\d+)/g;
    return timegm($second, $minute, $hour, $day, $month - 1, $year);
}

# The task this worker runs. PVE names a worker process after the task's UPID, which holds the node, the task type,
# its ID (the VM) and the user or API token that started it.
sub current_task {
    my ($upid, $node, $type, $id, $user) = $0
        =~ m/^task (UPID:([A-Za-z0-9.-]+):[0-9A-F]{8}:[0-9A-F]{8,9}:[0-9A-F]{8}:([a-z]+):([^:]*):([^:]+):)$/
        or return undef;
    return { upid => $upid, node => $node, type => $type, id => $id, user => $user };
}

# Where the backups are. The folder is a bucket on S3, a folder inside the share on SMB, and an absolute folder on
# the node otherwise.
sub load_repository {
    my ($data) = @_;

    my $repository = {
        mode => value($data, 'repository.mode', 'mode'),
        path => value($data, 'repository.path', 'relative', 1) // '',
    };
    my $smb = lookup($data, 'repository.smb');
    my $s3 = lookup($data, 'repository.s3');

    if ($repository->{mode} eq 's3') {
        die "run file: repository.smb goes with mode file\n" if defined($smb);
        die "run file: repository.s3 is missing\n" if ref($s3) ne 'HASH';
        $repository->{folder} = value($data, 'repository.folder', 'bucket');
        $repository->{s3} = {
            endpoint => value($data, 'repository.s3.endpoint', 'endpoint', 1),
            region => value($data, 'repository.s3.region', 'region', 1),
            access_key => value($data, 'repository.s3.access_key', 'access_key', 1),
            path_style => flag($data, 'repository.s3.path_style', 0),
            verify_tls => flag($data, 'repository.s3.verify_tls', 1),
            # How nbdkit-abr-plugin reads a restore's chains; without them it uses its own defaults for S3.
            read_threads => integer($data, 'repository.s3.read_threads', 0, 64, 1),
            read_ahead => integer($data, 'repository.s3.read_ahead', 0, 256, 1),
        };
        return $repository;
    }

    die "run file: repository.s3 goes with mode s3\n" if defined($s3);
    if (defined($smb)) {
        die "run file: repository.smb must be an object\n" if ref($smb) ne 'HASH';
        $repository->{folder} = value($data, 'repository.folder', 'relative');
        $repository->{smb} = {
            share => value($data, 'repository.smb.share', 'share'),
            username => value($data, 'repository.smb.username', 'username'),
            domain => value($data, 'repository.smb.domain', 'domain', 1),
            version => value($data, 'repository.smb.version', 'smb_version', 1),
            seal => flag($data, 'repository.smb.seal', 0),
        };
    } else {
        $repository->{folder} = value($data, 'repository.folder', 'absolute');
    }
    return $repository;
}

# The options of a backup; immutability holds on S3 only.
sub load_options {
    my ($data, $repository) = @_;

    my $options = {
        compression => integer($data, 'options.compression', 0, 22, 1),
        bwlimit => integer($data, 'options.bwlimit', 1, undef, 1),
        parallel_disks => integer($data, 'options.parallel_disks', 1, 16, 1) // 1,
        fleecing_storage => value($data, 'options.fleecing_storage', 'storage', 1),
    };
    return $options if !defined(lookup($data, 'options.immutability'));

    die "run file: options.immutability needs an S3 repository\n" if $repository->{mode} ne 's3';
    my $days = integer($data, 'options.immutability.retention_days', 1, 36500, 1);
    my $till = value($data, 'options.immutability.retention_till', 'timestamp', 1);
    die "run file: options.immutability takes one of retention_days and retention_till\n"
        if defined($days) == defined($till);
    $options->{immutability} = {
        mode => value($data, 'options.immutability.mode', 'immutability'),
        retention_days => $days,
        retention_till => $till,
    };
    return $options;
}

# A backup of a restore chain: its name, or a path of names below the repository's path, such as <session>/<name>,
# when the chain spans the folders of several sessions.
sub chain_entry {
    my ($device, $entry) = @_;

    die "run file: disks.$device.chain must hold backup names\n" if !defined($entry) || ref($entry);
    my ($clean) = "$entry" =~ $PATTERN{chain_name}
        or die "run file: disks.$device.chain has an invalid backup name\n";
    return $clean;
}

#
# The digests of the indexes of a chain's backups, in the chain's order, for nbdkit-abr-plugin: undef for a backup whose
# digest was not recorded. Answers undef when the run file gives none.
#
sub index_digests {
    my ($device, $digests, $count) = @_;

    return undef if !defined($digests);
    die "run file: disks.$device.index_digests must hold a digest or null for each backup of the chain\n"
        if ref($digests) ne 'ARRAY' || @$digests != $count;
    return [map {
        my $clean;
        if (defined($_)) {
            ($clean) = "$_" =~ $PATTERN{index_digest}
                or die "run file: disks.$device.index_digests has an invalid digest\n";
        }
        $clean;
    } @$digests];
}

sub load_disks {
    my ($data, $kind) = @_;

    my $disks = lookup($data, 'disks');
    die "run file: disks is missing\n" if ref($disks) ne 'HASH' || !%$disks;

    my $result = {};
    for my $key (sort keys %$disks) {
        my ($device) = $key =~ $PATTERN{device} or die "run file: disk '$key' is not a device name\n";
        if ($kind eq 'backup') {
            $result->{$device} = {
                name => value($data, "disks.$device.name", 'name'),
                bitmap => value($data, "disks.$device.bitmap", 'bitmap'),
                size => integer($data, "disks.$device.size", 1, undef, 1),
                progress_timeout => integer($data, "disks.$device.progress_timeout", 1, undef, 1),
            };
        } else {
            my $chain = $disks->{$device}->{chain};
            die "run file: disks.$device.chain is missing\n" if ref($chain) ne 'ARRAY' || !@$chain;
            die "run file: disks.$device.chain is too long\n" if @$chain > 1000;
            $result->{$device} = {
                size => integer($data, "disks.$device.size", 1),
                chain => [map { chain_entry($device, $_) } @$chain],
                index_digests => index_digests($device, $disks->{$device}->{index_digests}, scalar(@$chain)),
            };
        }
    }
    return $result;
}

#
# Reads and checks the run file of one backup or restore. It must be a regular file that belongs to root and is
# readable by root only, of version 1 and the given kind, meant for this task's user and this storage, and not
# expired; every value must match the schema. The caller checks the VM or the archive against the task.
#
# Returns undef when there is no run file, and dies with the reason otherwise.
#
sub load_run {
    my ($file, $kind, $storeid) = @_;

    my @stat = lstat($file) or return undef;
    die "run file $file is not a regular file\n" if !S_ISREG($stat[2]);
    die "run file $file must belong to root and be readable by root only\n"
        if $stat[4] != $OWNER_UID || ($stat[2] & 077);
    die "run file $file is larger than " . ($MAX_SIZE >> 20) . " MiB\n" if $stat[7] > $MAX_SIZE;

    open(my $fh, '<:raw', $file) or die "cannot read run file $file: $!\n";
    my $text = do { local $/; <$fh> };
    close($fh);
    my $data = eval { JSON::PP->new->utf8->decode($text) };
    die "run file $file is not valid JSON\n" if ref($data) ne 'HASH';
    die "run file $file is not an abr-pve-run file\n" if ($data->{format} // '') ne 'abr-pve-run';
    die "run file $file has version " . ($data->{version} // 'none') . ", this provider reads version 1\n"
        if ($data->{version} // '') ne '1';
    die "run file $file is for a " . ($data->{kind} // 'unknown kind') . ", not a $kind\n"
        if ($data->{kind} // '') ne $kind;

    my $run = {
        file => $file,
        kind => $kind,
        run_id => value($data, 'run_id', 'run_id'),
        created => value($data, 'created', 'timestamp'),
        expires => value($data, 'expires', 'timestamp'),
        task_user => value($data, 'task_user', 'task_user'),
        storage => value($data, 'storage', 'storage'),
        repository => load_repository($data),
        disks => load_disks($data, $kind),
    };

    if ($kind eq 'backup') {
        $run->{vmid} = value($data, 'vmid', 'vmid');
        $run->{options} = load_options($data, $run->{repository});
    } else {
        $run->{archive} = value($data, 'archive', 'archive');
        $run->{target_vmid} = value($data, 'target_vmid', 'vmid');
        $run->{guest_config} = value($data, 'guest_config', 'config');
        $run->{firewall_config} = value($data, 'firewall_config', 'config', 1);
    }

    my $task = current_task() or die "AltaStor runs start only as PVE tasks\n";
    die "run file $file expired at $run->{expires}\n" if epoch($run->{expires}) < time();
    die "run file $file is for tasks of $run->{task_user}, this task runs as $task->{user}\n"
        if $task->{user} ne $run->{task_user};
    die "run file $file is for storage $run->{storage}, this task uses $storeid\n" if $run->{storage} ne $storeid;
    $run->{task} = $task;

    my $holder = exists($data->{secrets}) ? $data : fetch_secrets($file, $run->{run_id});
    $run->{secrets} = { map { $_ => value($holder, "secrets.$_", 'secret', 1) } qw(key secret_key smb_password) };
    die "run file: secrets.smb_password goes with an SMB repository\n"
        if defined($run->{secrets}->{smb_password}) && !$run->{repository}->{smb};
    return $run;
}

# Secrets a task has taken from abr-node-helper, by run file and run. A restore reads its restore file in more than one
# provider object of the same task: qemu-server makes one to check the guest config and another to restore the disks.
# The helper hands the secrets over only once, so the task keeps them in memory for as long as it runs.
my %fetched;

# The secrets of a run whose file leaves them out, from abr-node-helper's socket next to the run file. The helper
# answers only the task the run file names, and only once.
sub fetch_secrets {
    my ($file, $run_id) = @_;

    my $cached = $fetched{"$file\0$run_id"};
    return $cached if $cached && $cached->{pid} == $$;
    (my $path = $file) =~ s/\.json$/.secrets/;
    my $socket = IO::Socket::UNIX->new(Type => SOCK_STREAM, Peer => $path)
        or die "the secrets of run $run_id are not on offer: AltaStor hands them over only to the task it starts\n";
    $socket->autoflush(1);
    print {$socket} "$run_id\n";
    my $reply = '';
    my $select = IO::Select->new($socket);
    while (length($reply) <= 1 << 20 && $select->can_read($SECRETS_TIMEOUT)) {
        my $got = sysread($socket, my $chunk, 65536);
        last if !$got;
        $reply .= $chunk;
    }
    close($socket);
    my $data = eval { JSON::PP->new->utf8->decode($reply) };
    die "abr-node-helper did not hand the secrets of run $run_id to this task\n" if ref($data) ne 'HASH';
    die "abr-node-helper answered for another run than $run_id\n" if ($data->{run_id} // '') ne $run_id;
    die "abr-node-helper sent no secrets for run $run_id\n" if ref($data->{secrets}) ne 'HASH';
    # A child the task forks takes no secrets from memory: it must be the task to have them.
    $fetched{"$file\0$run_id"} = { secrets => $data->{secrets}, pid => $$ };
    return $data;
}

# Replaces a result file at once, so that abr-core never reads half of one.
sub write_result {
    my ($file, $result) = @_;

    my $temporary = "$file.tmp.$$";
    open(my $fh, '>:raw', $temporary) or die "cannot write $temporary: $!\n";
    chmod(0600, $temporary) or die "cannot restrict $temporary: $!\n";
    print {$fh} JSON::PP->new->utf8->canonical->pretty->encode($result) or die "cannot write $temporary: $!\n";
    close($fh) or die "cannot write $temporary: $!\n";
    rename($temporary, $file) or die "cannot replace $file: $!\n";
    return;
}

1;
