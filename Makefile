# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
#   make test                 the unit tests, under taint checks as pvedaemon runs the provider
#   make binaries             abr-nbd-tool and nbdkit-abr-plugin, built from the abr-disk-tools submodule
#   make install DESTDIR=...  what the package installs: the Perl modules, the binaries and the nbd module's
#                             loading at boot
#   make deb                  the package, build/abr-pve-backup_<version>_<arch>.deb
#
# The binaries are built first and on their own, because abr-disk-tools fetches the AWS SDK through vcpkg while it
# configures; the package is then put together from what was built, with no network and no build tools.

# The package's version is the provider's. The binaries carry it too, with the abr-disk-tools commit they come from.
VERSION := $(shell perl -ne 'print $$1 if /^our \$$VERSION = .([0-9.]+).;/' src/PVE/BackupProvider/Plugin/Abr.pm)
DISK_TOOLS := $(shell git -C abr-disk-tools rev-parse --short=12 HEAD)

BUILD = build
TOOLS_BUILD = $(BUILD)/disk-tools
NBD_TOOL = $(TOOLS_BUILD)/bin/abr-nbd-tool
NBDKIT_PLUGIN = $(TOOLS_BUILD)/lib/nbdkit-abr-plugin.so

PERL5DIR = /usr/share/perl5
LIBDIR = /usr/lib/abr
MODULES_LOAD_DIR = /usr/lib/modules-load.d
MODPROBE_DIR = /usr/lib/modprobe.d

.PHONY: test binaries install deb

test:
	prove -T -Isrc -It/lib t/

# Only what the provider runs: no VMware backends, no unit tests, and the nbdkit plugin required.
binaries:
	cmake -S abr-disk-tools -B $(TOOLS_BUILD) -G Ninja -DABR_TARGET=linux -DCMAKE_BUILD_TYPE=Release \
	    -DABR_ENABLED_TOOLS=nbd -DABR_BUILD_NBDKIT_PLUGIN=ON -DABR_DISK_WITH_VDDK=OFF -DABR_DISK_WITH_SOAP=OFF \
	    -DABR_BACKUP_BUILD_UNIT_TESTS=OFF -DABR_VERSION=$(VERSION) -DABR_VERSION_STRING=$(VERSION)+g$(DISK_TOOLS)
	cmake --build $(TOOLS_BUILD) --target abr-nbd-tool nbdkit-abr-plugin

install:
	@test -x $(NBD_TOOL) -a -f $(NBDKIT_PLUGIN) || { echo "build the binaries first: make binaries" >&2; exit 1; }
	for module in $$(cd src && find PVE -name '*.pm'); do \
	    install -D -m 0644 "src/$$module" "$(DESTDIR)$(PERL5DIR)/$$module" || exit 1; \
	done
	install -D -m 0755 $(NBD_TOOL) "$(DESTDIR)$(LIBDIR)/abr-nbd-tool"
	install -D -m 0755 src/abr-node-helper "$(DESTDIR)$(LIBDIR)/abr-node-helper"
	install -D -m 0644 $(NBDKIT_PLUGIN) "$(DESTDIR)$(LIBDIR)/nbdkit-abr-plugin.so"
	install -D -m 0644 package/modules-load.conf "$(DESTDIR)$(MODULES_LOAD_DIR)/abr-pve-backup.conf"
	install -D -m 0644 package/modprobe.conf "$(DESTDIR)$(MODPROBE_DIR)/abr-pve-backup.conf"

deb:
	package/build-deb.sh "$(VERSION)" "$(BUILD)" "$(TOOLS_BUILD)"
