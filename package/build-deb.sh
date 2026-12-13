#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
# Puts the abr-pve-backup package together from the binaries "make binaries" built and the Perl modules:
#
#   build-deb.sh VERSION BUILD_DIR TOOLS_BUILD_DIR
#
# It needs dpkg-dev, and no network: the licences of what the binaries contain come from the vcpkg tree the binaries
# were built with.
set -eu
umask 022

version=$1
build=$2
tools=$3

arch=$(dpkg --print-architecture)
root=$build/package
doc=$root/usr/share/doc/abr-pve-backup
deb=$build/abr-pve-backup_${version}_$arch.deb

rm -rf "$root" "$deb"
# The same version as the package's, also when make would count it again, as for a tree with changes.
make --no-print-directory install DESTDIR="$root" VERSION="$version"

# The release binaries keep their symbol tables, which a package does not need. The plugin keeps what nbdkit loads.
strip --strip-all "$root/usr/lib/abr/abr-nbd-tool"
strip --strip-unneeded "$root/usr/lib/abr/nbdkit-abr-plugin.so"

install -D -m 0644 package/copyright "$doc/copyright"
install -m 0644 package/THIRD-PARTY-NOTICES README.md "$doc/"
gzip -9n -c CHANGELOG.md > "$doc/changelog.gz"

# Every port vcpkg installed for the binaries is linked into them; its helpers for CMake are not.
triplet=$(sed -n 's/^VCPKG_TARGET_TRIPLET:STRING=//p' "$tools/CMakeCache.txt")
mkdir -p "$doc/licenses"
for license in "$tools/vcpkg_installed/$triplet/share"/*/copyright; do
    port=$(basename "$(dirname "$license")")
    case $port in vcpkg-*) continue ;; esac
    install -m 0644 "$license" "$doc/licenses/$port"
done
install -m 0644 package/licenses/* "$doc/licenses/"

# dpkg-shlibdeps names the packages of the shared libraries the binaries load; it reads a debian/control.
# It runs in a scratch folder, so it gets the binaries by their absolute paths.
libdir=$(realpath "$root/usr/lib/abr")
scratch=$build/shlibdeps
rm -rf "$scratch"
mkdir -p "$scratch/debian"
printf 'Source: abr-pve-backup\n\nPackage: abr-pve-backup\nArchitecture: any\n' > "$scratch/debian/control"
shlibs=$(cd "$scratch" && dpkg-shlibdeps -O -e "$libdir/abr-nbd-tool" \
    -e "$libdir/nbdkit-abr-plugin.so" 2>/dev/null | sed -n 's/^shlibs:Depends=//p')
rm -rf "$scratch"
[ -n "$shlibs" ] || { echo "dpkg-shlibdeps found no dependencies" >&2; exit 1; }

mkdir -p "$root/DEBIAN"
size=$(du -sk "$root" | cut -f1)
sed -e "s/@VERSION@/$version/" -e "s/@ARCH@/$arch/" -e "s/@SIZE@/$size/" -e "s/@SHLIBS@/$shlibs/" \
    package/control.in > "$root/DEBIAN/control"
install -m 0755 package/postinst package/prerm package/postrm "$root/DEBIAN/"
(cd "$root" && find usr -type f -print0 | sort -z | xargs -0 md5sum) > "$root/DEBIAN/md5sums"

dpkg-deb --root-owner-group -Zxz --build "$root" "$deb"
