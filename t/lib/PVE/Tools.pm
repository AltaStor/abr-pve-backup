# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)

package PVE::Tools;

# Test stand-in for the PVE::Tools functions the provider uses, with the same calling conventions.

use strict;
use warnings;

use Exporter qw(import);
use POSIX ();

our @EXPORT_OK = qw(run_command file_read_firstline lock_file);

# Runs a command and passes each line of its output to outfunc; dies when it fails.
sub run_command {
    my ($cmd, %param) = @_;

    my $pid = open(my $out, '-|') // die "cannot fork: $!\n";
    if (!$pid) {
        open(STDERR, '>&', \*STDOUT);
        exec { $cmd->[0] } @$cmd or POSIX::_exit(127);
    }
    while (my $line = <$out>) {
        chomp($line);
        ($param{outfunc} // sub {})->($line);
    }
    close($out);
    die "command '@$cmd' failed: exit code " . ($? >> 8) . "\n" if $?;
    return;
}

sub file_read_firstline {
    my ($file) = @_;

    open(my $fh, '<', $file) or return undef;
    my $line = <$fh>;
    chomp($line) if defined($line);
    return $line;
}

# Runs the code as PVE's lock_file does, without the lock: the result, or undef with the error in $@.
sub lock_file {
    my ($file, $timeout, $code, @param) = @_;

    return eval { $code->(@param) };
}

1;
