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
t/                the unit tests; t/lib stands in for the PVE modules they touch, t/bin for the binaries
```

The provider installs nothing on its own: `make install` puts the Perl modules
where PVE loads them from, and the binaries go to `/usr/lib/abr`. Every node of
a cluster needs the modules before an "abr" storage is added, or PVE warns about
the unknown storage type on every command. PVE's daemons (pvedaemon, pveproxy,
pvestatd, pvescheduler) load the storage plugin when they start.

The formats are the contract with abr-core: see [formats/README.md](formats/README.md).

## Tests

```bash
make test
```

runs the unit tests in `t/` under Perl's taint checks, as pvedaemon runs the
provider. They need only Perl's core modules, not PVE: the provider is called in
the order vzdump and a restore call it, with stand-ins for `abr-nbd-tool` and
nbdkit that record what they were given.
