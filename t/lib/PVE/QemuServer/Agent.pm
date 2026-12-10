# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)

package PVE::QemuServer::Agent;

# Test stand-in for qemu-server's guest agent functions: a thaw is the agent's command, which dies with its error.

use strict;
use warnings;

use PVE::QemuServer::Monitor;

sub guest_fs_thaw {
    my ($vmid) = @_;

    PVE::QemuServer::Monitor::mon_cmd($vmid, 'guest-fsfreeze-thaw');
    return;
}

1;
