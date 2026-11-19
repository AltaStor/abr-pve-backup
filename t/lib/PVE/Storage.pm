# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)

package PVE::Storage;

# Test stand-in for PVE's storage module: only the API version the plugin asks for, which a test can change.

use strict;
use warnings;

our $APIVER = 16;

sub APIVER {
    return $APIVER;
}

1;
