# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)

# Stand-in for PVE::Syscall of libpve-common-perl: the number of the system calls the provider makes.

package PVE::Syscall;

use strict;
use warnings;

BEGIN { require 'syscall.ph'; }

use constant prctl => SYS_prctl();

1;
