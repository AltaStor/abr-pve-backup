# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)

package PVE::QemuServer::Monitor;

# Test stand-in for qemu-server's QMP and guest agent commands: each command is recorded with its arguments and
# answered from %ANSWERS, by a value, or by code that gets the arguments and may die as a failed command does. A
# command without an answer succeeds with nothing.

use strict;
use warnings;

use Exporter qw(import);

our @EXPORT_OK = qw(mon_cmd);

our %ANSWERS;
our @CALLS;

sub mon_cmd {
    my ($vmid, $command, %arguments) = @_;

    push @CALLS, [$command, { %arguments }];
    my $answer = $ANSWERS{$command};
    return ref($answer) eq 'CODE' ? $answer->(%arguments) : $answer;
}

1;
