# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)

package PVE::QemuConfig;

# Test stand-in for qemu-server's VM configs: the parsed config of each VM, which a test sets.

use strict;
use warnings;

our %CONFIGS;

sub load_config {
    my ($class, $vmid) = @_;

    return $CONFIGS{$vmid} // die "configuration file '/etc/pve/qemu-server/$vmid.conf' does not exist\n";
}

1;
