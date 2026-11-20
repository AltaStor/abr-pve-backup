# abr-pve-backup

The AltaStor backup provider for Proxmox VE 9: a storage plugin and a backup
provider for PVE's Backup Provider API, and the package that installs them on
every node of a cluster together with the binaries they run.

abr-core drives every backup and restore. It writes a run file for the task to
`/run/abr` over SSH and starts the task through PVE's REST API; the provider
reads the run file and does the work on the node:

- **Backup:** vzdump hands each disk of the VM to the provider as an NBD
  export, with a QEMU dirty bitmap for incrementals. The provider runs one
  `abr-nbd-tool backup` per disk, which writes the `.abr` backup to the
  repository.
- **Restore:** the provider serves each disk's chain of backups with nbdkit and
  `nbdkit-abr-plugin`, attaches it as a kernel NBD device, and PVE's `qemu-img`
  copies it onto the target storage.

The provider reports back through a result file next to the run file. It starts
nothing on its own: a task without a run file, or started by another user than
the one the run file names, is refused, so backups started from the PVE GUI or
by PVE backup jobs fail.

## Layout

```
src/PVE/Storage/Custom/AbrPlugin.pm
                  the storage, type "abr": names restore points and hands tasks to the provider, and lists,
                  removes and prunes nothing, since AltaStor keeps the restore points
src/PVE/BackupProvider/Plugin/Abr.pm
                  the provider: the methods PVE calls for backups and restores
src/PVE/BackupProvider/Plugin/Abr/
                  RunFile.pm    reads and checks run files, writes result files
                  Command.pm    the command lines of abr-nbd-tool, nbdkit and the SMB mount wrapper
                  Process.pm    secrets on pipes, and several tools at once with their output passed on
                  NbdDevice.pm  free kernel NBD devices for restores
formats/          the run and result files: JSON schemas, examples and the format description
abr-disk-tools/   submodule: abr-nbd-tool and nbdkit-abr-plugin, built into the package
package/          the package: its control template, maintainer scripts, copyright, third-party notices and the
                  script that puts it together
t/                the unit tests; t/lib stands in for the PVE modules they touch, t/bin for the binaries
```

The formats are the contract with abr-core: see [formats/README.md](formats/README.md).

## The package

```bash
git submodule update --init abr-disk-tools
git -C abr-disk-tools submodule update --init abr-backup-lib abr-disk-lib
make binaries
make deb
```

`make binaries` builds `abr-nbd-tool` and `nbdkit-abr-plugin` in release mode from the abr-disk-tools submodule, with
only what the provider runs. Its configure fetches the AWS SDK through vcpkg (`$VCPKG_ROOT` or `~/vcpkg`), and the
build needs what abr-disk-tools' README lists for Linux, libnbd and nbdkit's plugin headers included. Build on
Debian 13, the base of Proxmox VE 9, so that the package depends on the libraries the nodes have.

`make deb` puts `build/abr-pve-backup_<version>_<arch>.deb` together from what was built, with `dpkg-deb`; it needs
only dpkg-dev. The version is the provider's `$VERSION` in `Abr.pm`, and the binaries report it too, with the
abr-disk-tools commit they come from, such as `0.1.0+ga41733c2db93`.

The package installs:

- the Perl modules in `/usr/share/perl5/PVE`, where PVE loads them from;
- `abr-nbd-tool` and `nbdkit-abr-plugin.so` in `/usr/lib/abr`;
- `/usr/lib/modules-load.d/abr-pve-backup.conf`, which loads the `nbd` kernel module at boot for restores, and
  `/usr/lib/modprobe.d/abr-pve-backup.conf`, which gives it 64 devices instead of 16, one for each restore running at
  once;
- the copyright, the third-party notices and their licences in `/usr/share/doc/abr-pve-backup`.

It depends on nbdkit, nbd-client and cifs-utils from Debian, and on PVE 9's storage library. Installing it loads the
`nbd` module and reloads PVE's daemons (pvedaemon, pveproxy, pvestatd, pvescheduler), which load the storage plugin
when they start; running tasks go on. Every node of a cluster needs the package before an "abr" storage is added, and
the storage has to go before the package does, or PVE warns about the unknown storage type on every command.

The binaries link the AWS SDK, OpenSSL, curl and zlib statically, as vcpkg builds them, so a security fix in one of
those reaches the nodes with a new build of the package, not with Debian's updates.

## Tests

```bash
make test
```

runs the unit tests in `t/` under Perl's taint checks, as pvedaemon runs the
provider. They need only Perl's core modules, not PVE: the provider is called in
the order vzdump and a restore call it, with stand-ins for `abr-nbd-tool` and
nbdkit that record what they were given.
