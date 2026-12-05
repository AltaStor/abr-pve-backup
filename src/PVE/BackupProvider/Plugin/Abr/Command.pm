# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)

package PVE::BackupProvider::Plugin::Abr::Command;

# The command lines the provider runs: abr-nbd-tool for the backup of a disk, nbdkit with nbdkit-abr-plugin to serve
# one for a restore, and the wrapper that first mounts an SMB share in a private mount namespace. Every value comes
# from a run file that RunFile checked, or from PVE through a pattern, so the lines are free of taint.
#
# Secrets never appear on a command line. abr-nbd-tool reads its keys on standard input; nbdkit and mount.cifs read
# theirs from pipes, whose descriptor numbers the caller passes in.

use strict;
use warnings;

use Exporter qw(import);

our @EXPORT_OK = qw(tool_keys backup_command nbdkit_command repository_wrapper);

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

# What abr-nbd-tool reads with --stdin-keys, or undef when there is nothing to read.
sub tool_keys {
    my ($secrets) = @_;

    my $text = '';
    $text .= "key=$secrets->{key}\n" if defined($secrets->{key});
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
    if (my $s3 = $repository->{s3}) {
        push @cmd, '--endpoint', $s3->{endpoint} if defined($s3->{endpoint});
        push @cmd, '--region', $s3->{region} if defined($s3->{region});
        push @cmd, '--access-key', $s3->{access_key} if defined($s3->{access_key});
        push @cmd, '--path-style' if $s3->{path_style};
        push @cmd, '--no-verify-tls' if !$s3->{verify_tls};
    }
    push @cmd, '--bwlimit', $options->{bwlimit} if defined($options->{bwlimit});
    return \@cmd;
}

#
# nbdkit serving the chain of one disk, read-only, in the foreground on a Unix socket, and ending with the process
# that started it. The keys come from the descriptors given; undef where the run file has no such key.
#
sub nbdkit_command {
    my ($run, %disk) = @_;

    my $repository = $run->{repository};
    my @cmd = ('nbdkit', '-f', '-r', '-U', $disk{socket}, '-P', $disk{pidfile}, '--exit-with-parent', nbdkit_plugin(),
               'folder=' . folder($repository));
    push @cmd, "path=$repository->{path}" if length($repository->{path});
    push @cmd, 'chain=' . join(',', @{ $disk{chain} });
    push @cmd, "key=-$disk{key_fd}" if defined($disk{key_fd});

    if (my $s3 = $repository->{s3}) {
        push @cmd, 'mode=s3';
        push @cmd, "endpoint=$s3->{endpoint}" if defined($s3->{endpoint});
        push @cmd, "region=$s3->{region}" if defined($s3->{region});
        push @cmd, "access-key=$s3->{access_key}" if defined($s3->{access_key});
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

1;
