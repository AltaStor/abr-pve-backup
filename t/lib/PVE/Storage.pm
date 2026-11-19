package PVE::Storage;

# Test stand-in for PVE's storage module: only the API version the plugin asks for, which a test can change.

use strict;
use warnings;

our $APIVER = 16;

sub APIVER {
    return $APIVER;
}

1;
