# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)

package PVE::BackupProvider::Plugin::Abr;

# The AltaStor backup provider. PVE calls it for backups and restores on an "abr" storage, and it takes its
# instructions from the run file abr-core wrote for the task:
#
# - a backup runs abr-nbd-tool for each disk PVE exports over NBD, several disks at a time;
# - a restore serves each disk's chain of backups with nbdkit and nbdkit-abr-plugin on a kernel NBD device, which
#   PVE's qemu-img copies to the target storage.
#
# Progress and outcome go to a result file next to the run file. The run file holds the secrets and is deleted when
# the task ends; the result file is abr-core's to read and delete.
#
# abr-core stops a backup through the provider rather than by stopping its task: it leaves a stop file next to the run
# file, and the provider fails the backup at its next step. vzdump then takes its own error path, which thaws the guest,
# removes the snapshot access and the fleecing images, and unlocks the VM. A stopped task gets SIGKILL 5 s after
# SIGTERM, and vzdump takes SIGTERM during a guest freeze for a failed freeze and goes on, so a stop of the task can
# kill it before any of that runs.

use strict;
use warnings;

use File::Path qw(make_path);
use JSON::PP;
use POSIX qw(strftime WNOHANG);
use Time::HiRes qw(time);

use PVE::Tools qw(run_command);

use PVE::BackupProvider::Plugin::Abr::Command
    qw(tool_keys backup_command nbdkit_command repository_wrapper how_ended mount_failure tool_failure);
use PVE::BackupProvider::Plugin::Abr::Fleecing qw(free_leftovers);
use PVE::BackupProvider::Plugin::Abr::NbdDevice;
use PVE::BackupProvider::Plugin::Abr::Process qw(secret_pipe spawn run_jobs);
use PVE::BackupProvider::Plugin::Abr::RunFile qw(load_run write_result now);

use base qw(PVE::BackupProvider::Plugin::Base);

# The package's version, written here from VERSION when the package is built; 0.0.0 in the source tree.
our $VERSION = '0.0.0';

# Run and result files, and the logs of nbdkit. Tests change them.
our $RUN_DIR = '/run/abr';
our $LOG_DIR = '/var/log/abr';

# How long nbdkit may take to listen on its socket.
our $NBDKIT_TIMEOUT = 120;
# How long nbdkit gets to end after a restore of a disk, before it is killed. A stopped task gets SIGKILL 5 s after
# SIGTERM, and qemu-server still removes the new volumes after this cleanup. Tests shorten it.
our $NBDKIT_STOP_GRACE = 2;

# The restores this process has named in the task log, by process and run.
my %announced;

# Values PVE hands over pass a pattern before they reach a command line or a result.
my %PVE_VALUE = (
    vmid => qr/^([1-9][0-9]{2,8})$/,
    start_time => qr/^([0-9]{1,12})$/,
    device => qr/^(drive-[a-z]+[0-9]+(?:-backup)?)$/,
    size => qr/^([1-9][0-9]{0,19})$/,
    socket => qr/^(\/[A-Za-z0-9_.\/-]+)$/,
    bitmap => qr/^([A-Za-z0-9_.:-]+)$/,
    bitmap_mode => qr/^(none|new|reuse)$/,
);

sub pve_value {
    my ($what, $value) = @_;

    my ($clean) = ($value // '') =~ $PVE_VALUE{$what}
        or die "unexpected $what from PVE: '" . ($value // '') . "'\n";
    return $clean;
}

sub new {
    my ($class, $storage_plugin, $scfg, $storeid, $log_function) = @_;

    my $self = {
        'storage-plugin' => $storage_plugin,
        scfg => $scfg,
        storeid => $storeid,
        'log-function' => $log_function,
        guests => {},
        restores => {},
        'restore-states' => {},
    };
    return bless $self, $class;
}

sub info {
    my ($self, $level, $message) = @_;

    $self->{'log-function'}->($level, $message);
    return;
}

sub provider_name {
    return 'AltaStor';
}

sub describe_repository {
    my ($repository) = @_;

    my $where = $repository->{s3} ? "s3://$repository->{folder}"
        : $repository->{smb} ? join('/', grep { length } $repository->{smb}->{share}, $repository->{folder})
        : $repository->{folder};
    return join('/', grep { length } $where, $repository->{path});
}

# Why a tool was ended that reported no progress. It does not tell whether the repository or the VM's disk kept it
# waiting, so the message names both.
sub tool_silent {
    my ($repository, $seconds, $percent) = @_;

    my $done = defined($percent) ? " with the disk $percent% done" : '';
    return "abr-nbd-tool made no progress for $seconds seconds$done, so it was stopped: check "
        . describe_repository($repository) . ", the network to it, and the storage of the VM's disk";
}

# abr-nbd-tool and nbdkit-abr-plugin come from one build of abr-disk-tools; different versions mean a broken
# installation. Returns the version.
sub check_binaries {
    my ($self) = @_;

    my ($tool, $plugin);
    eval {
        run_command([PVE::BackupProvider::Plugin::Abr::Command::nbd_tool(), '--version'], timeout => 30,
            outfunc => sub { $tool //= $_[0] }, errfunc => sub {});
        run_command(['nbdkit', PVE::BackupProvider::Plugin::Abr::Command::nbdkit_plugin(), '--version'], timeout => 30,
            outfunc => sub { $plugin = $1 if $_[0] =~ m/^abr (\S+)$/ }, errfunc => sub {});
    };
    die "the AltaStor binaries do not run: $@" if $@;
    die "abr-nbd-tool " . ($tool // '?') . " and nbdkit-abr-plugin " . ($plugin // '?')
        . " are from different builds; reinstall abr-pve-backup\n" if !defined($tool) || ($plugin // '') ne $tool;
    return $tool;
}

sub job_init {
    return;
}

# Why the run was stopped, when abr-core has left a stop file for this run; undef otherwise. A stop file of another run
# of the VM, which an earlier session left, does not stop this one.
sub stop_requested {
    my ($state) = @_;

    my $file = $state->{stop_file} // return undef;
    open(my $fh, '<', $file) or return undef;
    my $run_id = <$fh> // '';
    close($fh);
    chomp($run_id);
    return $run_id eq $state->{run}->{run_id} ? 'the backup was stopped from AltaStor' : undef;
}

sub check_stop {
    my ($state) = @_;

    my $reason = stop_requested($state) // return;
    die "$reason\n";
}

sub job_cleanup {
    return;
}

#
# Backup
#

sub backup_get_mechanism {
    my ($self, $vmid, $vmtype) = @_;

    die "AltaStor backs up VMs only\n" if $vmtype ne 'qemu';
    return 'nbd';
}

# A backup needs a run file for this VM, meant for this task: AltaStor starts one vzdump task per VM, and a backup
# started anywhere else is refused.
# The name of a run's files: a storage other than the shared "abr" adds its own, so that the runs of backup servers
# with storages of their own never meet on a node.
sub run_name {
    my ($self, @parts) = @_;

    my $name = join('-', @parts);
    return $self->{storeid} eq 'abr' ? $name : "$name-$self->{storeid}";
}

sub backup_init {
    my ($self, $vmid, $vmtype, $start_time) = @_;

    die "AltaStor backs up VMs only\n" if $vmtype ne 'qemu';
    $vmid = pve_value(vmid => $vmid);
    $start_time = pve_value(start_time => $start_time);

    my $base = "$RUN_DIR/" . $self->run_name('backup', $vmid);
    my $file = "$base.json";
    my $run = load_run($file, 'backup', $self->{storeid})
        // die "no run file for VM $vmid: start backups of this storage from AltaStor\n";
    my $task = $run->{task};
    die "run file $file is for VM $run->{vmid}\n" if $run->{vmid} ne $vmid;
    die "this task backs up '$task->{id}', but AltaStor starts one task per VM\n"
        if $task->{type} ne 'vzdump' || $task->{id} ne $vmid;
    my $version = $self->check_binaries();

    my $name = "$vmid/qemu-$start_time";
    my $state = {
        run => $run,
        result_file => "$base.result.json",
        stop_file => "$base.stop",
        result => {
            format => 'abr-pve-result',
            version => 1,
            kind => 'backup',
            run_id => $run->{run_id},
            upid => $task->{upid},
            provider_version => $VERSION,
            node => $task->{node},
            storage => $self->{storeid},
            vmid => 0 + $vmid,
            archive => "backup/$name",
            status => 'running',
            error => undef,
            started => now(),
            finished => undef,
            warnings => [],
            guest_config => undef,
            firewall_config => undef,
            disks => {},
        },
    };
    $self->{guests}->{$vmid} = $state;
    write_result($state->{result_file}, $state->{result});
    $self->info('info', "run $run->{run_id}: backup of VM $vmid to " . describe_repository($run->{repository})
        . " with abr-nbd-tool $version");
    check_stop($state);
    $self->free_fleecing_leftovers($state, $vmid);
    return { 'archive-name' => $name };
}

# Fleecing images an interrupted backup of the VM left on the storage the run file names, whose names vzdump is about
# to allocate again. One that stays is a warning: the backup goes on, and vzdump says if the name is taken.
sub free_fleecing_leftovers {
    my ($self, $state, $vmid) = @_;

    my $storeid = $state->{run}->{options}->{fleecing_storage} // return;
    my $warnings = eval { free_leftovers($storeid, $vmid, sub { $self->info(@_) }) };
    if (my $err = $@) {
        chomp($err);
        $warnings = ["left-over fleecing images on $storeid were not looked for: $err"];
    }
    return if !@$warnings;
    $self->info('warn', $_) for @$warnings;
    push @{ $state->{result}->{warnings} }, @$warnings;
    write_result($state->{result_file}, $state->{result});
    return;
}

# The bitmap modes come from the run file. A disk whose size changed since abr-core read the VM's config gets a new
# bitmap, so its backup is a full.
sub backup_vm_query_incremental {
    my ($self, $vmid, $volumes) = @_;

    my $state = $self->{guests}->{$vmid} or die "no backup of VM $vmid in progress\n";
    check_stop($state);
    my $run = $state->{run};
    my $result = $state->{result};
    my $modes = {};
    for my $key (sort keys %$volumes) {
        my $device = pve_value(device => $key);
        my $disk = $run->{disks}->{$device}
            or die "disk $device is not in the run file: the VM changed after AltaStor prepared the backup\n";
        my $size = pve_value(size => $volumes->{$key}->{size});
        my $mode = $disk->{bitmap};
        if ($mode eq 'use' && defined($disk->{size}) && $disk->{size} != $size) {
            $mode = 'new';
            push @{ $result->{warnings} }, "$device is $size bytes, the run file expected $disk->{size}: full backup";
        }
        $result->{disks}->{$device} = {
            name => $disk->{name},
            size => 0 + $size,
            bitmap_requested => $mode,
            bitmap_granted => undef,
            bitmap_name => undef,
            kind => undef,
            status => 'pending',
            error => undef,
            stopped_by => undef,
            started => undef,
            finished => undef,
            tool => undef,
        };
        $modes->{$device} = $mode if $mode ne 'none';
    }
    for my $device (sort keys %{ $run->{disks} }) {
        push @{ $result->{warnings} }, "$device of the run file is not part of this backup" if !$volumes->{$device};
    }
    write_result($state->{result_file}, $result);
    return $modes;
}

# Passes a line of a tool on: progress every ten percent, the JSON result into the job, errors to the task log.
sub tool_line {
    my ($self, $job, $stream, $line) = @_;

    my $device = $job->{label};
    if ($stream eq 'stderr') {
        push @{ $job->{errors} }, $line if length($line);
        $self->info('warn', "$device: $line") if length($line);
    } elsif ($job->{json} || $line =~ m/^\{/) {
        push @{ $job->{json} }, $line;
    } elsif ($line =~ m/^([0-9]{1,3})%$/) {
        $job->{percent} = $1;
        return if $1 < $job->{progress} + 10;
        $job->{progress} = $1;
        $self->info('info', "$device: $1%");
    } elsif (length($line)) {
        $self->info('info', "$device: $line");
    }
    return;
}

# Records a disk that is not backed up because another one failed: a warning, since that one carries the cause.
sub disk_stopped {
    my ($self, $job, $what, $failed) = @_;

    my $disk = $job->{disk};
    $disk->{status} = 'error';
    $disk->{error} = "$what, since $failed failed";
    $disk->{stopped_by} = $failed;
    $self->info('warn', "$job->{label}: $disk->{error}");
    return;
}

# Records how the backup of one disk ended. Returns whether it succeeded, for the others to go on.
sub tool_done {
    my ($self, $state, $job, $status, $error) = @_;

    my $disk = $job->{disk};
    my $device = $job->{label};
    my $tool = $job->{json} ? eval { JSON::PP->new->decode(join("\n", @{ $job->{json} })) } : undef;
    $disk->{tool} = $tool if ref($tool) eq 'HASH';
    $disk->{finished} = now();

    if (!defined($error) && $status == 0 && ref($tool) eq 'HASH' && ($tool->{status} // '') eq 'ok') {
        $disk->{status} = 'ok';
        $self->info('info', sprintf('%s: %s backup %s, %d bytes read, %d stored', $device, $disk->{kind},
            $disk->{name}, $tool->{raw_data_size} // 0, $tool->{stored_data_size} // 0));
    } elsif (defined($job->{silent}) && !$job->{stopped}) {
        $disk->{status} = 'error';
        $disk->{error} = tool_silent($state->{run}->{repository}, $job->{silent}, $job->{percent});
        $state->{cause} //= $device;
        $self->info('err', "$device: $disk->{error}");
    } elsif (defined($job->{stopped_by})) {
        $self->disk_stopped($job, 'stopped', $job->{stopped_by});
    } elsif ($job->{stopped}) {
        $disk->{status} = 'error';
        $disk->{error} = 'stopped, since the backup was stopped';
        $self->info('warn', "$device: $disk->{error}");
    } else {
        my $reason = tool_failure($state->{run}->{repository}, $status, $job->{errors}, $tool, $error);
        $disk->{status} = 'error';
        $disk->{error} = $reason;
        $state->{cause} //= $device;
        $self->info('err', "$device: $reason");
    }
    $self->info('warn', "$device: abr-nbd-tool (PID $job->{pid}) was killed but does not end: the node still waits for a"
        . ' share or a disk it uses') if $job->{held};
    write_result($state->{result_file}, $state->{result});
    return $disk->{status} eq 'ok';
}

sub backup_vm {
    my ($self, $vmid, $guest_config, $volumes, $info) = @_;

    my $state = $self->{guests}->{$vmid} or die "no backup of VM $vmid in progress\n";
    # A stop during the guest freeze, which vzdump runs after the bitmap query, ends the backup here.
    check_stop($state);
    my $run = $state->{run};
    my $result = $state->{result};
    $result->{guest_config} = "$guest_config";
    $result->{firewall_config} = $info->{'firewall-config'};
    write_result($state->{result_file}, $result);

    my $keys = tool_keys($run->{repository}, $run->{secrets});
    my $smb = $run->{repository}->{smb};
    make_path($PVE::BackupProvider::Plugin::Abr::Command::MOUNT_POINT) if $smb;

    my @jobs;
    for my $key (sort keys %$volumes) {
        my $volume = $volumes->{$key};
        my $device = pve_value(device => $key);
        my $disk = $result->{disks}->{$device} or die "disk $device was not part of the bitmap query\n";
        my $granted = pve_value(bitmap_mode => $volume->{'bitmap-mode'} // 'none');
        $disk->{bitmap_granted} = $granted;
        $disk->{bitmap_name} = $granted eq 'none' ? undef : pve_value(bitmap => $volume->{'bitmap-name'});
        $disk->{kind} = $granted eq 'reuse' ? 'incremental' : 'full';

        my $cmd = backup_command($run, device => $device, name => $disk->{name},
            nbd_path => pve_value(socket => $volume->{'nbd-path'}),
            bitmap => $granted eq 'reuse' ? $disk->{bitmap_name} : undef, keys => defined($keys));
        push @jobs, {
            label => $device,
            disk => $disk,
            input => $keys,
            progress => -10,
            progress_timeout => $run->{disks}->{$device}->{progress_timeout},
            prepare => sub {
                my ($job) = @_;
                $disk->{status} = 'running';
                $disk->{started} = now();
                write_result($state->{result_file}, $result);
                $self->info('info', "$device: $disk->{kind} backup to $disk->{name}, bitmap $granted");
                return () if !$smb;
                my ($reader, $fd) = secret_pipe($run->{secrets}->{smb_password});
                ($job->{cmd}, $job->{env}) = repository_wrapper($run->{repository}, $fd, 0, @$cmd);
                return ($reader);
            },
            cmd => $cmd,
        };
    }

    my $limit = $run->{options}->{parallel_disks};
    $self->info('info', scalar(@jobs) . " disks, up to $limit at a time") if @jobs > 1;
    run_jobs(\@jobs,
        limit => $limit,
        line => sub { $self->tool_line(@_) },
        done => sub { $self->tool_done($state, @_) },
        skipped => sub {
            my ($job, $why, $failed) = @_;
            return $self->disk_stopped($job, 'not started', $failed) if $why eq 'failed';
            $job->{disk}->{status} = 'error';
            $job->{disk}->{error} = 'not started, since the backup was stopped';
        },
        stop => sub { stop_requested($state) },
    );
    write_result($state->{result_file}, $result);

    # The message names the disks that failed, not those stopped because of them, and the reason of the first to fail.
    my $disks = $result->{disks};
    my @failed = grep { $disks->{$_}->{status} ne 'ok' && !defined($disks->{$_}->{stopped_by}) } sort keys %$disks;
    my $cause = $state->{cause} // $failed[0];
    die "backup of @failed failed: $disks->{$cause}->{error}\n" if @failed;
    return;
}

sub backup_container_prepare {
    die "AltaStor backs up VMs only\n";
}

sub backup_container {
    die "AltaStor backs up VMs only\n";
}

# Records the outcome and deletes the run file, whose secrets are not needed any more.
sub backup_cleanup {
    my ($self, $vmid, $vmtype, $success, $info) = @_;

    my $state = delete $self->{guests}->{$vmid} or return { stats => { 'archive-size' => 0 } };
    my $result = $state->{result};
    my $error = $info->{error} // 'the backup failed';
    chomp($error);
    $result->{status} = $success ? 'ok' : 'error';
    $result->{error} = $success ? undef : $error;
    $result->{finished} = now();

    my $stored = 0;
    for my $disk (values %{ $result->{disks} }) {
        if ($disk->{status} eq 'running') {
            $disk->{status} = 'error';
            $disk->{error} = $error;
        } elsif ($disk->{status} eq 'pending') {
            $disk->{status} = 'error';
            $disk->{error} = 'not started';
        }
        $stored += $disk->{tool}->{stored_data_size} // 0 if ref($disk->{tool}) eq 'HASH';
    }
    write_result($state->{result_file}, $result);
    unlink($state->{run}->{file});
    return { stats => { 'archive-size' => $stored } };
}

# vzdump offers the task log to keep with the backup. abr-core reads the log through PVE's API as the task runs, and
# keeps it with the session, so the provider keeps no copy.
sub backup_handle_log_file {
    return;
}

#
# Restore
#

# The restore file of a restore point, read once per restore. Its archive and target VM must be this task's.
sub restore_state {
    my ($self, $volname) = @_;

    return $self->{'restore-states'}->{$volname} if $self->{'restore-states'}->{$volname};
    my (undef, $name) = $self->{'storage-plugin'}->parse_volname($volname);
    my ($vmid, $ctime) = $name =~ m!^([0-9]+)/qemu-([0-9]+)$! or die "unexpected archive '$name'\n";
    my $base = "$RUN_DIR/" . $self->run_name('restore', $vmid, $ctime);
    my $file = "$base.json";
    my $run = load_run($file, 'restore', $self->{storeid})
        // die "no restore file for $volname: AltaStor restore points are restored from AltaStor\n";
    my $task = $run->{task};
    die "restore file $file is for $run->{archive}\n" if $run->{archive} ne "backup/$name";
    die "this task restores to VM '$task->{id}', the restore file to VM $run->{target_vmid}\n"
        if $task->{type} ne 'qmrestore' || $task->{id} ne $run->{target_vmid};
    my $version = $self->check_binaries();

    my $state = {
        run => $run,
        result_file => "$base.result.json",
        result => {
            format => 'abr-pve-result',
            version => 1,
            kind => 'restore',
            run_id => $run->{run_id},
            upid => $task->{upid},
            provider_version => $VERSION,
            node => $task->{node},
            storage => $self->{storeid},
            archive => $run->{archive},
            target_vmid => 0 + $run->{target_vmid},
            status => 'running',
            error => undef,
            started => now(),
            finished => undef,
            warnings => [],
            disks => {
                map {
                    $_ => {
                        size => $run->{disks}->{$_}->{size},
                        status => 'pending',
                        error => undef,
                        started => undef,
                        finished => undef,
                        nbd_device => undef,
                    }
                } keys %{ $run->{disks} }
            },
        },
    };
    $self->{'restore-states'}->{$volname} = $state;
    write_result($state->{result_file}, $state->{result});
    # qemu-server reads the restore file in two provider objects of one task; the task log names the run once.
    $self->info('info', "run $run->{run_id}: restore of $run->{archive} to VM $run->{target_vmid} from "
        . describe_repository($run->{repository}) . " with nbdkit-abr-plugin $version")
        if !$announced{"$$\0$run->{run_id}"}++;
    return $state;
}

sub restore_get_mechanism {
    return ('qemu-img', 'qemu');
}

sub archive_get_guest_config {
    my ($self, $volname) = @_;

    return $self->restore_state($volname)->{run}->{guest_config};
}

sub archive_get_firewall_config {
    my ($self, $volname) = @_;

    return $self->restore_state($volname)->{run}->{firewall_config};
}

sub restore_vm_init {
    my ($self, $volname) = @_;

    my $disks = $self->restore_state($volname)->{run}->{disks};
    return { map { $_ => { size => $disks->{$_}->{size} } } keys %$disks };
}

# Why nbdkit ended, from its exit status and the errors in its log.
sub nbdkit_failure {
    my ($restore, $status, $repository) = @_;

    # Only what this nbdkit wrote: the log may hold an earlier restore of the same disk. A mount that failed wrote the
    # log's last line, which says "mount error(N)" rather than "error:".
    my (@lines, @errors);
    if (open(my $fh, '<', $restore->{log})) {
        seek($fh, $restore->{log_start}, 0);
        @lines = grep { length } map { chomp; $_ } <$fh>;
        @errors = map { s/^nbdkit: (?:[a-z]+\[[0-9]+\]: )?error: //r } grep { m/error:/ } @lines;
        close($fh);
    }
    my $code = ($status & 127) ? undef : $status >> 8;
    return mount_failure($repository, \@lines)
        if $repository->{smb} && defined($code) && $code == $PVE::BackupProvider::Plugin::Abr::Command::MOUNT_FAILED;
    return join('; ', @errors[-3 .. -1]) if @errors > 3;
    return @errors ? join('; ', @errors) : how_ended('nbdkit', $status);
}

# Whether nbdkit ended; waits up to a few seconds for it to.
sub ended {
    my ($pid, $seconds) = @_;

    for (0 .. $seconds * 10) {
        return 1 if waitpid($pid, WNOHANG) == $pid;
        select(undef, undef, undef, 0.1) if $seconds;
    }
    return 0;
}

# Starts nbdkit for one disk and attaches it to a kernel NBD device, which it returns.
sub serve_disk {
    my ($self, $run, $device, $source) = @_;

    my $repository = $run->{repository};
    make_path($RUN_DIR, $LOG_DIR);
    make_path($PVE::BackupProvider::Plugin::Abr::Command::MOUNT_POINT) if $repository->{smb};
    my $base = "$RUN_DIR/restore-$$-$device";
    unlink("$base.pid", "$base.sock");
    my $restore = { base => $base, log => "$LOG_DIR/nbdkit-$run->{target_vmid}-$device-"
        . strftime('%Y%m%d-%H%M%S', localtime) . '.log' };

    my (@pipes, %fds);
    my $secrets = $run->{secrets};
    my %keys = (key_fd => $secrets->{key});
    @keys{qw(access_fd secret_fd)} = ($repository->{s3}->{access_key}, $secrets->{secret_key}) if $repository->{s3};
    for my $name (grep { defined($keys{$_}) } sort keys %keys) {
        my ($reader, $fd) = secret_pipe($keys{$name});
        push @pipes, $reader;
        $fds{$name} = $fd;
    }
    my $cmd = nbdkit_command($run, socket => "$base.sock", pidfile => "$base.pid", chain => $source->{chain},
                             index_digests => $source->{index_digests}, %fds);
    my $env = {};
    if ($repository->{smb}) {
        my ($reader, $fd) = secret_pipe($secrets->{smb_password});
        push @pipes, $reader;
        ($cmd, $env) = repository_wrapper($repository, $fd, 1, @$cmd);
    }
    $restore->{log_start} = -s $restore->{log} // 0;
    # A stop of the task must not end nbdkit while the kernel still sends it reads: the device would keep them
    # pending until it is detached, and LVM, which scans every device, would wait for them. nbdkit ends once its
    # device is detached, or with the task's process.
    my $child = eval { spawn(cmd => $cmd, env => $env, log => $restore->{log}, own_group => 1) };
    my $error = $@;
    close($_) for @pipes;
    die $error if $error;
    $restore->{pid} = $child->{pid};
    $self->{restores}->{$device} = $restore;

    # nbdkit ended: what it left behind goes, and its log says why.
    my $failed = sub {
        delete $self->{restores}->{$device};
        unlink("$base.pid", "$base.sock");
        die nbdkit_failure($restore, $?, $repository) . "\n";
    };

    # nbdkit writes its pidfile once it listens. On a file repository it has opened the chain by then; on S3 it opens
    # the chain afterwards, and attaching fails if that fails.
    my $deadline = time() + $NBDKIT_TIMEOUT;
    while (!(-e "$base.pid" && -S "$base.sock")) {
        $failed->() if ended($restore->{pid}, 0);
        die "nbdkit did not listen within $NBDKIT_TIMEOUT seconds\n" if time() > $deadline;
        select(undef, undef, undef, 0.1);
    }

    my ($run_name) = $run->{file} =~ m{([^/]+)\.json$};
    my $owner = { run => $run_name, upid => $run->{task}->{upid}, pidfile => "$base.pid" };
    my $nbd = eval { PVE::BackupProvider::Plugin::Abr::NbdDevice::attach("$base.sock", $owner) };
    if (my $attach_error = $@) {
        $failed->() if ended($restore->{pid}, 3);
        die $attach_error;
    }
    $restore->{device} = $nbd;
    return $nbd;
}

sub restore_vm_volume_init {
    my ($self, $volname, $device_name, $info) = @_;

    my $state = $self->restore_state($volname);
    my $run = $state->{run};
    my $device = pve_value(device => $device_name);
    my $source = $run->{disks}->{$device} or die "disk $device is not in the restore file\n";
    my $disk = $state->{result}->{disks}->{$device};
    $disk->{status} = 'serving';
    $disk->{started} = now();
    write_result($state->{result_file}, $state->{result});

    my $path = eval { $self->serve_disk($run, $device, $source) };
    if (my $error = $@) {
        chomp($error);
        $disk->{status} = 'error';
        $disk->{error} = $error;
        $disk->{finished} = now();
        write_result($state->{result_file}, $state->{result});
        die "$device: $error\n";
    }
    $disk->{nbd_device} = $path;
    write_result($state->{result_file}, $state->{result});
    my $count = scalar(@{ $source->{chain} });
    $self->info('info', "serving $device from a chain of $count backup" . ($count == 1 ? '' : 's') . " at $path");
    return { 'qemu-img-path' => $path };
}

sub restore_vm_volume_cleanup {
    my ($self, $volname, $device_name, $info) = @_;

    my ($device) = ($device_name // '') =~ $PVE_VALUE{device} or return;
    my $restore = delete $self->{restores}->{$device} or return;
    if ($restore->{device}) {
        eval { PVE::BackupProvider::Plugin::Abr::NbdDevice::detach($restore->{device}) };
        $self->info('warn', "detaching $restore->{device} failed: $@") if $@;
    }
    # A read that waits for a repository that does not answer keeps nbdkit from ending; it writes nothing, so it can
    # be killed.
    kill('TERM', $restore->{pid});
    if (!ended($restore->{pid}, $NBDKIT_STOP_GRACE)) {
        kill('KILL', $restore->{pid});
        waitpid($restore->{pid}, 0);
    }
    unlink("$restore->{base}.pid", "$restore->{base}.sock");

    my $state = $self->{'restore-states'}->{$volname} or return;
    my $disk = $state->{result}->{disks}->{$device} or return;
    $disk->{status} = 'released' if $disk->{status} eq 'serving';
    $disk->{finished} = now();
    write_result($state->{result_file}, $state->{result});
    return;
}

# PVE skips restore_vm_volume_cleanup when its own check of a source path fails, so leftovers are released here too.
sub restore_vm_cleanup {
    my ($self, $volname) = @_;

    $self->restore_vm_volume_cleanup($volname, $_, {}) for sort keys %{ $self->{restores} };
    my $state = delete $self->{'restore-states'}->{$volname} or return;
    my $result = $state->{result};
    my $disks = $result->{disks};
    my @failed = grep { $disks->{$_}->{status} eq 'error' } sort keys %$disks;
    my @unserved = grep { $disks->{$_}->{status} eq 'pending' } sort keys %$disks;
    $result->{status} = @failed || @unserved ? 'error' : 'ok';
    $result->{error} = @failed ? "serving @failed failed"
        : @unserved ? "the restore ended before @unserved were served"
        : undef;
    $result->{finished} = now();
    write_result($state->{result_file}, $result);
    unlink($state->{run}->{file});
    return;
}

sub restore_container_init {
    die "AltaStor restores VMs only\n";
}

sub restore_container_cleanup {
    die "AltaStor restores VMs only\n";
}

1;
