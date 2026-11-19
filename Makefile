# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
#   make test                 the unit tests, under taint checks as pvedaemon runs the provider
#   make install DESTDIR=...  the Perl modules, where PVE loads them from

PERL5DIR = /usr/share/perl5

.PHONY: test install

test:
	prove -T -Isrc -It/lib t/

install:
	cd src && find PVE -name '*.pm' -exec install -D -m 0644 {} "$(DESTDIR)$(PERL5DIR)/{}" \;
