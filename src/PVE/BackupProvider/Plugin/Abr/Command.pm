# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)

package PVE::BackupProvider::Plugin::Abr::Command;

# The command lines the provider runs: abr-nbd-tool for the backup of a disk and for the check of a repository, nbdkit
# with nbdkit-abr-plugin to serve a disk for a restore, and the wrapper that first mounts an SMB share in a private
# mount namespace; and why such a command failed. Every value comes from a run file that RunFile checked, or from PVE
# through a pattern, so the lines are free of taint.
#
# Secrets never appear on a command line, and neither does the S3 access key, which every local user could read there.
# abr-nbd-tool reads its keys on standard input; nbdkit and mount.cifs read theirs from pipes, whose descriptor numbers
# the caller passes in.

use strict;
use warnings;

use Config;
use Exporter qw(import);

our @EXPORT_OK = qw(tool_keys backup_command check_command nbdkit_command repository_wrapper how_ended mount_failure
    tool_failure);

# Where the package installs the binaries, and where each process mounts an SMB share. Tests change both.
our $LIB_DIR = '/usr/lib/abr';
our $MOUNT_POINT = '/run/abr/mnt';

# Mounts the share in the mount namespace unshare created and replaces itself with the command, which keeps the PID
# and stays the only process holding the mount, so the mount ends with it. The password's descriptor is closed first.
# Arguments: that descriptor, the share, the mount point, the mount options, the command.
# It runs in bash, because dash redirects only descriptors 0 to 9.
my $MOUNT_WRAPPER = 'fd=$1; mount -t cifs "$2" "$3" -o "$4" || exit 32; eval "exec $fd<&-"; shift 4; exec "$@"';

# The exit status of the wrapper when the mount failed.
our $MOUNT_FAILED = 32;

sub nbd_tool {
    return "$LIB_DIR/abr-nbd-tool";
}

sub nbdkit_plugin {
    return "$LIB_DIR/nbdkit-abr-plugin.so";
}

# The folder the binaries see: the bucket on S3, the folder under the private mount on SMB, the folder itself
# otherwise.
sub folder {
    my ($repository) = @_;

    return join('/', grep { length } $MOUNT_POINT, $repository->{folder}) if $repository->{smb};
    return $repository->{folder};
}

# What abr-nbd-tool reads with --stdin-keys for a repository and the run's secrets, or undef when there is nothing to
# read.
sub tool_keys {
    my ($repository, $secrets) = @_;

    my $access_key = $repository->{s3} ? $repository->{s3}->{access_key} : undef;
    my $text = '';
    $text .= "key=$secrets->{key}\n" if defined($secrets->{key});
    $text .= "access-key=$access_key\n" if defined($access_key);
    $text .= "secret-key=$secrets->{secret_key}\n" if defined($secrets->{secret_key});
    return length($text) ? "$text\n" : undef;
}

#
# The backup of one disk:
#   device    the drive ID, which is also the NBD export's name
#   name      the backup's name in the repository
#   nbd_path  the Unix socket PVE exports the disk on
#   bitmap    the dirty bitmap of an incremental; undef for a full
#   keys      whether keys come on standard input
#
sub backup_command {
    my ($run, %disk) = @_;

    my $repository = $run->{repository};
    my $options = $run->{options};
    my @cmd = (nbd_tool(), 'backup', '--json');
    push @cmd, '--stdin-keys' if $disk{keys};
    # PVE exports a disk for a backup through a fleecing image, which --discard frees as the backup goes.
    push @cmd, '--nbd', $disk{nbd_path}, '--export', $disk{device}, '--discard';
    push @cmd, '--mode', $repository->{mode}, '--folder', folder($repository);
    push @cmd, '--path', $repository->{path} if length($repository->{path});
    push @cmd, '--create-folder', '--name', $disk{name};
    push @cmd, '-c', $options->{compression} if defined($options->{compression});
    push @cmd, '--type', 'incremental', '--change-id', $disk{bitmap} if defined($disk{bitmap});

    if (my $immutability = $options->{immutability}) {
        push @cmd, '--immutable', $immutability->{mode};
        push @cmd, '--retention', $immutability->{retention_days} if defined($immutability->{retention_days});
        push @cmd, '--retention-till', $immutability->{retention_till} if defined($immutability->{retention_till});
    }
    push @cmd, s3_options($repository->{s3});
    push @cmd, '--bwlimit', $options->{bwlimit} if defined($options->{bwlimit});
    return \@cmd;
}

# abr-nbd-tool's options for an S3 repository, without its access key, which tool_keys gives; none for the others.
sub s3_options {
    my ($s3) = @_;

    return () if !$s3;
    my @options;
    push @options, '--endpoint', $s3->{endpoint} if defined($s3->{endpoint});
    push @options, '--region', $s3->{region} if defined($s3->{region});
    push @options, '--path-style' if $s3->{path_style};
    push @options, '--no-verify-tls' if !$s3->{verify_tls};
    return @options;
}

#
# The check of a repository: abr-nbd-tool's info, which opens the repository as a backup opens it and writes nothing.
# It opens the bucket on S3, and the top folder of the share on SMB, since the folders of a run do not exist before its
# first backup creates them. keys says whether keys come on standard input.
#
sub check_command {
    my ($repository, %opts) = @_;

    my @cmd = (nbd_tool(), 'info', '--json');
    push @cmd, '--stdin-keys' if $opts{keys};
    push @cmd, '--mode', $repository->{mode}, '--folder', $repository->{smb} ? $MOUNT_POINT : $repository->{folder};
    push @cmd, s3_options($repository->{s3});
    return \@cmd;
}

#
# nbdkit serving the chain of one disk, read-only, in the foreground on a Unix socket, and ending with the process
# that started it. The keys come from the descriptors given; undef where the run has no such key.
#
sub nbdkit_command {
    my ($run, %disk) = @_;

    my $repository = $run->{repository};
    my @cmd = ('nbdkit', '-f', '-r', '-U', $disk{socket}, '-P', $disk{pidfile}, '--exit-with-parent', nbdkit_plugin(),
               'folder=' . folder($repository));
    push @cmd, "path=$repository->{path}" if length($repository->{path});
    push @cmd, 'chain=' . join(',', @{ $disk{chain} });
    my @digests = @{ $disk{index_digests} // [] };
    push @cmd, 'index-digest=' . join(',', map { $_ // '-' } @digests) if grep { defined($_) } @digests;
    push @cmd, "key=-$disk{key_fd}" if defined($disk{key_fd});

    if (my $s3 = $repository->{s3}) {
        push @cmd, 'mode=s3';
        push @cmd, "endpoint=$s3->{endpoint}" if defined($s3->{endpoint});
        push @cmd, "region=$s3->{region}" if defined($s3->{region});
        push @cmd, "access-key=-$disk{access_fd}" if defined($disk{access_fd});
        push @cmd, "secret-key=-$disk{secret_fd}" if defined($disk{secret_fd});
        push @cmd, 'path-style=' . ($s3->{path_style} ? 'true' : 'false');
        push @cmd, 'verify-tls=' . ($s3->{verify_tls} ? 'true' : 'false');
        push @cmd, "threads=$s3->{read_threads}" if defined($s3->{read_threads});
        push @cmd, "read-ahead=$s3->{read_ahead}" if defined($s3->{read_ahead});
    }
    return \@cmd;
}

#
# A command that works on the repository, as it is, or for an SMB share through the mount wrapper in a new mount
# namespace, read-only when asked. Takes the descriptor of the pipe that holds the share's password. Returns the
# command and the environment variables to add.
#
# Every mount has its own SMB connection (nosharesock), and shows folders as 0700 and files as 0600, since backuplib
# refuses a repository folder that is more open than 0750.
#
sub repository_wrapper {
    my ($repository, $password_fd, $readonly, @cmd) = @_;

    my $smb = $repository->{smb} or return (\@cmd, {});
    my @options = ("username=$smb->{username}", 'nosharesock', 'noperm', 'dir_mode=0700', 'file_mode=0600');
    push @options, "domain=$smb->{domain}" if defined($smb->{domain});
    push @options, "vers=$smb->{version}" if defined($smb->{version});
    push @options, 'seal' if $smb->{seal};
    push @options, 'ro' if $readonly;
    my $wrapped = ['unshare', '--mount', '--', 'bash', '-c', $MOUNT_WRAPPER, 'abr-mount',
                   $password_fd, $smb->{share}, $MOUNT_POINT, join(',', @options), @cmd];
    return ($wrapped, { PASSWD_FD => $password_fd });
}

# How a process ended, from its wait status: with an exit code, or by a signal, which leaves no exit code.
sub how_ended {
    my ($name, $status) = @_;

    return "$name ended by a signal" if !defined($status);
    my $signal = $status & 127;
    return "$name ended with exit code " . ($status >> 8) if !$signal;
    my $signame = (split(' ', $Config{sig_name}))[$signal];
    return "$name was ended by " . ($signame ? "SIG$signame" : "signal $signal");
}

# Why the mount wrapper could not mount the share, from the last line mount wrote before its pointer to the manual,
# which mount.cifs adds after most errors. mount.cifs writes "could not connect to <address>" for each address it tried
# and then "Unable to find suitable address." on the same line, which the reason separates.
sub mount_failure {
    my ($repository, $lines) = @_;

    my ($said) = reverse(grep { !m/^Refer to the mount\.cifs\(8\) manual page/ } @$lines);
    $said //= 'no reason given';
    $said =~ s/(?<=\S)(?=mount error\(|Unable to find suitable address)/; /g;
    return "mounting $repository->{smb}->{share} failed: $said";
}

# Why abr-nbd-tool failed, from its wait status, the lines it wrote on standard error, its JSON result, and the error
# that kept it from starting. Its last lines on standard error say most, also when it was interrupted and its result
# says no more than "command failed": the first of them is often the cause, such as a repository that does not
# answer, and the last what failed with it.
sub tool_failure {
    my ($repository, $status, $errors, $tool, $error) = @_;

    my $code = defined($status) && !($status & 127) ? $status >> 8 : undef;
    return mount_failure($repository, $errors // []) if $repository->{smb} && defined($code) && $code == $MOUNT_FAILED;
    my @said = map { s/^Error: //r } @{ $errors // [] };
    my $reason = $error // (@said ? join('; ', @said > 3 ? @said[-3 .. -1] : @said) : undef)
        // (ref($tool) eq 'HASH' ? $tool->{error} : undef) // how_ended('abr-nbd-tool', $status);
    chomp($reason);
    $reason =~ s/^Error: //;
    return $reason;
}

1;
