# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
#   make test                 the unit tests, under taint checks as pvedaemon runs the provider
#   make binaries             abr-nbd-tool and nbdkit-abr-plugin, built from the abr-disk-tools submodule
#   make install DESTDIR=...  what the package installs: the Perl modules, the binaries and the nbd module's
#                             loading at boot
#   make deb                  the package, build/abr-pve-backup_<version>_<arch>.deb
#   make version              prints the package's version
#
# The binaries are built first and on their own, because abr-disk-tools fetches the AWS SDK through vcpkg while it
# configures; the package is then put together from what was built, with no network and no build tools.

# The package's version: VERSION, then the build number and the commit of this repository, like 1.0.8+26.g0b90063.
# The build number counts the commits, so each commit makes a newer version, which abr-core installs on the nodes, and
# a rebuild of one commit makes the same version, which it leaves alone. Changes to tracked files not committed add the
# time of the build, .dirty20261205153000, so that each such build is newer still. Untracked files do not count: a
# package build lays its own debian/ over a copy of the checkout. Installing writes the version into the provider
# and the node helper, whose copies in the source tree say 0.0.0. A version on make's command line is taken as it is,
# for a build system without the history. The binaries carry VERSION and the abr-disk-tools commit they come from.
BASE_VERSION := $(shell cat VERSION)
ifneq ($(origin VERSION),command line)
BUILD_NUMBER := $(shell git rev-list --count HEAD 2>/dev/null)
COMMIT := $(shell git rev-parse --short=7 HEAD 2>/dev/null)
DIRTY := $(if $(shell git status --porcelain --untracked-files=no 2>/dev/null),.dirty$(shell date -u +%Y%m%d%H%M%S))
VERSION := $(BASE_VERSION)+$(BUILD_NUMBER).g$(COMMIT)$(DIRTY)
endif
SHALLOW := $(shell git rev-parse --is-shallow-repository 2>/dev/null)
DISK_TOOLS := $(shell git -C abr-disk-tools rev-parse --short=12 HEAD)

BUILD = build
TOOLS_BUILD = $(BUILD)/disk-tools
NBD_TOOL = $(TOOLS_BUILD)/bin/abr-nbd-tool
NBDKIT_PLUGIN = $(TOOLS_BUILD)/lib/nbdkit-abr-plugin.so

PERL5DIR = /usr/share/perl5
LIBDIR = /usr/lib/abr
MODULES_LOAD_DIR = /usr/lib/modules-load.d
MODPROBE_DIR = /usr/lib/modprobe.d
TMPFILES_DIR = /usr/lib/tmpfiles.d

.PHONY: test binaries install deb version version-check

test:
	prove -T -Isrc -It/lib t/

# Only what the provider runs: no VMware backends, no unit tests, and the nbdkit plugin required.
binaries:
	cmake -S abr-disk-tools -B $(TOOLS_BUILD) -G Ninja -DABR_TARGET=linux -DCMAKE_BUILD_TYPE=Release \
	    -DABR_ENABLED_TOOLS=nbd -DABR_BUILD_NBDKIT_PLUGIN=ON -DABR_DISK_WITH_VDDK=OFF -DABR_DISK_WITH_SOAP=OFF \
	    -DABR_BACKUP_BUILD_UNIT_TESTS=OFF -DABR_VERSION=$(BASE_VERSION) \
	    -DABR_VERSION_STRING=$(BASE_VERSION)+g$(DISK_TOOLS)
	cmake --build $(TOOLS_BUILD) --target abr-nbd-tool nbdkit-abr-plugin

version:
	@echo '$(VERSION)'

# A build number counted in a shallow clone, or outside git, would not grow with the commits.
version-check:
	@echo '$(BASE_VERSION)' | grep -Eqx '[0-9]+(\.[0-9]+){0,3}' || { echo "VERSION holds no version like 1.0.8" >&2; exit 1; }
	@test "$(origin VERSION)" = "command line" -o -n "$(BUILD_NUMBER)" -a "$(SHALLOW)" = false || \
	    { echo "the version needs a git checkout with its whole history, or VERSION=... for make" >&2; exit 1; }
	@echo '$(VERSION)' | grep -Eqx '[0-9][A-Za-z0-9.+~]*' || { echo "'$(VERSION)' is no package version" >&2; exit 1; }

install: version-check
	@test -x $(NBD_TOOL) -a -f $(NBDKIT_PLUGIN) || { echo "build the binaries first: make binaries" >&2; exit 1; }
	for module in $$(cd src && find PVE -name '*.pm'); do \
	    install -D -m 0644 "src/$$module" "$(DESTDIR)$(PERL5DIR)/$$module" || exit 1; \
	done
	install -D -m 0755 $(NBD_TOOL) "$(DESTDIR)$(LIBDIR)/abr-nbd-tool"
	install -D -m 0755 src/abr-node-helper "$(DESTDIR)$(LIBDIR)/abr-node-helper"
# abr-core reads the helper's version from this very line, so it keeps its form.
	for file in "$(DESTDIR)$(PERL5DIR)/PVE/BackupProvider/Plugin/Abr.pm" "$(DESTDIR)$(LIBDIR)/abr-node-helper"; do \
	    perl -pi -e 's/^our \$$VERSION = \x27[^\x27]+\x27;$$/our \$$VERSION = \x27$(VERSION)\x27;/' "$$file" && \
	    grep -qxF "our \$$VERSION = '$(VERSION)';" "$$file" || { echo "no version line in $$file" >&2; exit 1; }; \
	done
	install -D -m 0644 $(NBDKIT_PLUGIN) "$(DESTDIR)$(LIBDIR)/nbdkit-abr-plugin.so"
	install -D -m 0644 package/modules-load.conf "$(DESTDIR)$(MODULES_LOAD_DIR)/abr-pve-backup.conf"
	install -D -m 0644 package/modprobe.conf "$(DESTDIR)$(MODPROBE_DIR)/abr-pve-backup.conf"
	install -D -m 0644 package/tmpfiles.conf "$(DESTDIR)$(TMPFILES_DIR)/abr-pve-backup.conf"

deb: version-check
	package/build-deb.sh "$(VERSION)" "$(BUILD)" "$(TOOLS_BUILD)"
