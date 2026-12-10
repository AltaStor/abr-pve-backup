# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)

package PVE::BackupProvider::Plugin::Abr::Leftovers;

# What a vzdump task of an AltaStor backup leaves on its VM when it ends without its own clean-up, as when it is
# killed, and the repair of it.
#
# vzdump undoes its work in its error path: it tears down the snapshot access and the NBD server it set up in QEMU,
# detaches and frees the fleecing images, unlocks the VM, and stops a VM it started for the backup. A task that is
# killed runs none of it. The VM keeps the lock "backup", so every later backup fails with "VM is locked (backup)", and
# the snapshot access holds the fleecing images, which therefore cannot be freed. A kill during the guest agent's
# freeze also leaves the guest's file systems frozen once the agent has done the freeze.
#
# The repair does what vzdump's error path would have done, in its order. It acts only on a VM that still has the lock
# "backup": that lock was the killed task's, as no other task can take the VM while it stays, and it keeps others away
# until the repair is done. The caller makes sure that no task works on the VM any more. The lock goes last, and stays
# while QEMU still holds the snapshot access or the fleecing images.

use strict;
use warnings;

use Exporter qw(import);
use File::Path qw(remove_tree);
use JSON::PP;
use Time::HiRes qw(time);

our @EXPORT_OK = qw(clean_backup);

# How long the repair waits for a guest agent that is still busy with the freeze, for its file systems' state. PVE
# lets a freeze take an hour; a freeze hook that takes longer than this is reported rather than waited for. Tests
# shorten it.
our $THAW_WAIT = 300;

# How long one question to the guest agent may take before it is asked again.
our $AGENT_TIMEOUT = 10;

# Where qemu-server keeps a backup's NBD socket, in a folder named after the vzdump process.
our $QEMU_RUN_DIR = '/run/qemu-server';

sub first_line {
    my ($error) = @_;

    my ($line) = ($error // '') =~ m/^([^\n]*)/;
    return $line;
}

# Asks QEMU, and returns the error rather than dying with it. A command whose purpose is already met answers with one
# of the expected errors, which counts as done.
sub qemu_command {
    my ($vmid, $command, $expected, %arguments) = @_;

    eval { PVE::QemuServer::Monitor::mon_cmd($vmid, $command, %arguments) };
    my $error = $@ or return (1, undef);
    return (0, undef) if $expected && $error =~ $expected;
    return (0, first_line($error));
}

# The guest's file systems: 'frozen', 'thawed', or undef with the reason when the agent does not tell. A busy agent,
# such as one that still runs a freeze hook, is asked again until $THAW_WAIT has passed.
sub freeze_status {
    my ($vmid) = @_;

    my $deadline = time() + $THAW_WAIT;
    while (1) {
        my $status = eval {
            PVE::QemuServer::Monitor::mon_cmd($vmid, 'guest-fsfreeze-status', timeout => $AGENT_TIMEOUT, noerr => 1);
        };
        my $error = $@;
        if (!$error && ref($status) eq 'HASH' && $status->{error}) {
            $error = ref($status->{error}) eq 'HASH' ? $status->{error}->{desc} // 'unknown error' : $status->{error};
            $error = 'got timeout' if $status->{'error-is-timeout'};
        }
        return ($status, undef) if !$error && defined($status) && !ref($status);
        $error = first_line($error || 'no answer');
        return (undef, "the guest agent did not answer within $THAW_WAIT s: $error")
            if time() >= $deadline || $error !~ m/timeout/i;
        select(undef, undef, undef, 1);
    }
}

# Thaws the guest's file systems when they are frozen. Returns what was done, or what stays.
sub thaw_guest {
    my ($vmid) = @_;

    my ($status, $why) = freeze_status($vmid);
    return (undef, "the guest's file systems may stay frozen ($why); once the guest agent answers, thaw them with "
        . "qm guest cmd $vmid fsfreeze-thaw") if !defined($status);
    return () if $status ne 'frozen';
    eval { PVE::QemuServer::Agent::guest_fs_thaw($vmid) };
    if (my $error = $@) {
        return (undef, "the guest's file systems stay frozen: " . first_line($error) . "; thaw them with "
            . "qm guest cmd $vmid fsfreeze-thaw");
    }
    return ("thawed the guest's file systems, which the killed task had left frozen");
}

# The folders of the NBD sockets of vzdump processes that have ended.
sub remove_access_dirs {
    my ($vmid) = @_;

    for my $dir (glob("$QEMU_RUN_DIR/$vmid.backup-access.*")) {
        my ($path, $pid) = $dir =~ m{^(\Q$QEMU_RUN_DIR\E/$vmid\.backup-access\.([0-9]+))/?$} or next;
        remove_tree($path) if !kill(0, $pid);
    }
    return;
}

# The fleecing images the VM's config records.
sub recorded_fleecing {
    my ($vmid) = @_;

    my $conf = eval { PVE::QemuConfig->load_config($vmid) } // return [];
    my $recorded = $conf->{'special-sections'}->{fleecing}->{'fleecing-images'} // '';
    return [grep { length } split(/[\s,;]+/, $recorded)];
}

#
# Repairs what a killed vzdump task left on a VM. The arguments are a hash:
#   vmid              the VM
#   storage           the abr storage the backup went to, which names the snapshot access
#   fleecing_storage  the storage of the fleecing images, for images that no config records
#   freeze            whether the task asked the guest agent for a freeze, so that the guest may be frozen
#
# Returns a hash: lock, the VM's lock before the repair; done and left, what the repair did and what stays, each a
# sentence that says how to clear it.
#
sub clean_backup {
    my (%args) = @_;

    require PVE::QemuConfig;
    require PVE::QemuServer;
    require PVE::QemuServer::Agent;
    require PVE::QemuServer::Blockdev;
    require PVE::QemuServer::Helpers;
    require PVE::QemuServer::Monitor;
    require PVE::Storage;
    require PVE::BackupProvider::Plugin::Abr::Fleecing;

    my $vmid = $args{vmid};
    my $report = { lock => undef, done => [], left => [] };
    my $conf = PVE::QemuConfig->load_config($vmid);
    $report->{lock} = $conf->{lock};
    return $report if !defined($conf->{lock});
    if ($conf->{lock} ne 'backup') {
        push @{ $report->{left} }, "VM $vmid is locked $conf->{lock}, which is not a backup's lock: it stays";
        return $report;
    }
    my $done = $report->{done};
    my $left = $report->{left};
    my $held = 0;

    my $running = PVE::QemuServer::Helpers::vm_running_locally($vmid);
    if ($running) {
        # The NBD server runs once the snapshot access is set up, so it tells whether there was one. A teardown without
        # a snapshot access does nothing and succeeds.
        my ($stopped, $error) = qemu_command($vmid, 'nbd-server-stop', qr/NBD server not running/, timeout => 25);
        push @$left, "the NBD server of the backup may still run: $error" if $error;
        my $target = "snapshot-access:$args{storage}";
        my (undef, $kept) = qemu_command($vmid, 'backup-access-teardown', undef,
            'target-id' => $target, timeout => 60, success => JSON::PP::false);
        push @$done, "removed the snapshot access $target and its NBD exports from QEMU" if $stopped && !$kept;
        if ($kept) {
            push @$left, "QEMU may keep the snapshot access $target: $kept";
            $held = 1;
        }
        eval { PVE::QemuServer::Blockdev::detach_tpm_backup_node($vmid) };
        push @$left, 'QEMU may keep the TPM state attached for the backup: ' . first_line($@) if $@;
    }

    # Recorded images are detached from QEMU and freed, as qemu-server does before a backup; images a task killed
    # before it recorded them are freed by name.
    my $storecfg = PVE::Storage::config();
    my $recorded = recorded_fleecing($vmid);
    my @warnings;
    eval {
        PVE::QemuConfig::cleanup_fleecing_images($vmid, $storecfg, sub {
            my ($level, $message) = @_;
            push @warnings, first_line($message) if $level ne 'info';
        });
    };
    push @warnings, first_line($@) if $@;
    my %kept = map { $_ => 1 } @{ recorded_fleecing($vmid) };
    my @freed = grep { !$kept{$_} } @$recorded;
    push @$done, 'freed the fleecing images ' . join(', ', @freed) if @freed;
    if (%kept) {
        push @$left, 'fleecing images ' . join(', ', sort keys %kept) . ' stay ('
            . (join('; ', @warnings) || 'not freed') . '); stop and start the VM, then free them with '
            . join(' and ', map { "pvesm free $_" } sort keys %kept);
        $held = 1;
    }
    if (my $storeid = $args{fleecing_storage}) {
        my $warnings = eval {
            PVE::BackupProvider::Plugin::Abr::Fleecing::free_leftovers($storeid, $vmid, sub {
                my ($level, $message) = @_;
                push @$done, "freed the fleecing image $1, which no config recorded"
                    if $message =~ m/^removing fleecing image (\S+),/;
            });
        };
        push @$left, @{ $warnings // ["left-over fleecing images on $storeid were not looked for: " . first_line($@)] }
            if $@ || @{ $warnings // [] };
    }
    remove_access_dirs($vmid);

    if ($running && $args{freeze}) {
        my ($thawed, $stays) = thaw_guest($vmid);
        push @$done, $thawed if $thawed;
        push @$left, $stays if $stays;
    }

    # A VM that was not running gets started paused for the backup; one that has never run since is stopped again.
    if ($running && !$held) {
        my $status = eval { PVE::QemuServer::Monitor::mon_cmd($vmid, 'query-status') };
        if (ref($status) eq 'HASH' && ($status->{status} // '') eq 'prelaunch') {
            eval { PVE::QemuServer::vm_stop($storecfg, $vmid, 1) };
            if (my $error = $@) {
                push @$left, "VM $vmid, which vzdump started for the backup, still runs paused: " . first_line($error)
                    . "; stop it with qm stop $vmid --skiplock";
            } else {
                push @$done, "stopped VM $vmid, which vzdump had started for the backup";
            }
        }
    }

    if ($held) {
        push @$left, "VM $vmid keeps the lock backup while QEMU holds the snapshot access or the fleecing images; "
            . "once the VM was stopped and started, remove the lock with qm unlock $vmid";
        return $report;
    }
    eval { PVE::QemuConfig->remove_lock($vmid, 'backup') };
    if (my $error = $@) {
        push @$left, "VM $vmid keeps the lock backup: " . first_line($error) . "; remove it with qm unlock $vmid";
    } else {
        push @$done, "removed the lock backup of VM $vmid";
    }
    return $report;
}

1;
