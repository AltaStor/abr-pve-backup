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
src/PVE/Storage/Custom/      the storage plugin, storage type "abr"
src/PVE/BackupProvider/Plugin/
                             the provider; Abr/RunFile.pm reads and checks run files and writes result files
formats/                     the run and result files: JSON schemas, examples and the format description
abr-disk-tools/              submodule: abr-nbd-tool and nbdkit-abr-plugin, built into the package
t/                           the unit tests
```

The formats are the contract with abr-core: see [formats/README.md](formats/README.md).

## Tests

```bash
make test
```

runs the unit tests in `t/` under Perl's taint checks, as pvedaemon runs the
provider. They need only Perl's core modules, not PVE.
