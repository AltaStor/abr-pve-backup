# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)

package PVE::QemuServer::Blockdev;

# Test stand-in for qemu-server's block devices: detaching the TPM state's backup node is a QMP command.

use strict;
use warnings;

use PVE::QemuServer::Monitor;

sub detach_tpm_backup_node {
    my ($vmid) = @_;

    PVE::QemuServer::Monitor::mon_cmd($vmid, 'blockdev-del', 'node-name' => 'drive-tpmstate0-backup');
    return;
}

1;
