# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)

package PVE::QemuServer::Helpers;

# Test stand-in for qemu-server's helpers: whether a VM runs on this node, which a test sets.

use strict;
use warnings;

our %RUNNING;

sub vm_running_locally {
    my ($vmid) = @_;

    return $RUNNING{$vmid};
}

1;
