# Testing abr-pve-backup

What can be tested where: the provider and the node helper without PVE, the binaries without PVE, the whole path on a
Proxmox VE node, by hand or through the backup server, and the end-to-end tests that drive the backup server against a
test cluster.

- [Unit tests](#unit-tests)
- [The binaries](#the-binaries)
- [A node of the test cluster](#a-node-of-the-test-cluster)
- [A run by hand, as root](#a-run-by-hand-as-root)
- [A run the way the backup server makes it](#a-run-the-way-the-backup-server-makes-it)
- [Checking a run](#checking-a-run)
- [The node helper's refusals](#the-node-helpers-refusals)
- [Through the backup server](#through-the-backup-server)
- [End-to-end tests](#end-to-end-tests)

## Unit tests

```bash
make test
```

runs `t/*.t` with `prove -T`, under Perl's taint checks as pvedaemon runs the provider. They need Perl's core modules
only. Stand-ins for PVE's modules live in `t/lib`, and stand-ins for `abr-nbd-tool`, `nbdkit` and `nbd-client` in
`t/bin`; the stand-ins record what they were given, and fail the way the real tools do for names such as `*fail*`,
`*unreachable*` or `*slow*`.

| Test | What it covers |
| --- | --- |
| `run_file.t` | Run and result files: every check of the schema, expiry, owner and mode, the examples in `formats/` |
| `command.t` | The command lines of `abr-nbd-tool`, nbdkit and the SMB mount wrapper; neither a secret nor the S3 access key on any of them |
| `process.t` | Secrets on pipes, several tools at once, a failed tool stopping the others, a tool without progress, a stopped task |
| `nbd_device.t` | Choosing a free kernel NBD device under a lock, the next one when another user takes it, and the device's record |
| `provider.t` | Backups and restores in the order vzdump and qmrestore call the provider, with failures and refusals |
| `storage_plugin.t` | The `abr` storage's methods |
| `helper.t` | `abr-node-helper` under a scratch root: each command, its refusals, the secrets of a run going to its task alone, and what a killed restore leaves |

## The binaries

`abr-nbd-tool` and `nbdkit-abr-plugin` come from the abr-disk-tools submodule, which has end-to-end tests of its own:
backups of a `qemu-storage-daemon` export with a dirty bitmap, the way PVE exports a disk, and restores of the chains
served by nbdkit and read with `qemu-img`, each compared with the export. They need `qemu-utils`, `nbdkit` and
`libnbd-bin`. After `make binaries`:

```bash
ctest --test-dir build/disk-tools --output-on-failure
```

runs both in about ten seconds. The scripts are `abr-disk-tools/test/nbd/test-nbd-tool.sh` and
`abr-disk-tools/test/nbdkit/test-nbdkit-plugin.sh`; their headers say what each checks.

## A node of the test cluster

Install the package from `build/` on the node, with `apt` so that its dependencies come along:

```bash
apt install ./abr-pve-backup_<version>_amd64.deb
```

The backup server does the same before each run when the node has an older version. It does not replace a package
or a helper of the same version, so a rebuild under an unchanged version is installed by hand (`dpkg -i`), and its
helper is put in place with `update-helper`, see below. A run needs the `abr` storage, which the backup server's
setup adds; by hand:

```bash
pvesm add abr abr --content backup --prune-backups keep-all=1
```

## A run by hand, as root

A run file that carries its secrets itself is read as it is, so a root shell on the node can drive a run without the
backup server. Write `/run/abr/backup-<vmid>.json` from `formats/examples/backup-9002.json`, mode 0600, with
`task_user` set to `root@pam`, a run ID of its own, `expires` an hour ahead, the VM's disks as vzdump names them
(`drive-scsi0`, ...), `options.fleecing_storage` set to the storage of the `--fleecing` option below, and the
repository and its secrets. Then:

```bash
vzdump <vmid> --storage abr --mode snapshot --remove 0 --notification-mode legacy-sendmail \
    --fleecing enabled=1,storage=<storage for VM disks>
```

The provider leaves `/run/abr/backup-<vmid>.result.json` and the task log as `backup-<vmid>.log`. A restore takes
`/run/abr/restore-<vmid>-<ctime>.json` from `formats/examples/restore-9002-1795467995.json`, with the guest config,
each disk's chain of backup names and the target VM, and:

```bash
qmrestore abr:backup/<vmid>/qemu-<ctime> <target vmid> --unique 1
```

`<ctime>` is any number, as long as the archive name and the file name agree. Remove the result files afterwards.

## A run the way the backup server makes it

The backup server never writes to the node itself: everything goes through `abr-node-helper`, the forced command of
its SSH key, and the run's task starts with the inventory's API token. A test can do the same with that key:

1. `put-run backup-<vmid>.json`, with the run file on standard input and no `secrets` in it;
2. `check-repository`, with `{"repository": ..., "secrets": ...}` as one JSON line on standard input, the repository
   as the run file has it; it answers `{"reachable": true}`, or `false` with the `reason`, and then the run goes no
   further;
3. `hand-secrets backup-<vmid>`, with the secrets as one JSON line on standard input, `{"key": ..., "smb_password":
   ...}`; it answers `{"state":"ready"}`, and the secrets stay on offer until the task takes them, also when the SSH
   channel closes while the task runs;
4. `POST /nodes/<node>/vzdump` with the token whose user the run file names in `task_user`; the helper says
   `{"state":"handed"}` once the task took the secrets;
5. when the task has ended, `get-result backup-<vmid>.result.json` and `remove-run backup-<vmid>`.

A restore is the same with `restore-<vmid>-<ctime>` and `POST /nodes/<node>/qemu` with `archive` and `unique=1`. The
secrets are offered for the VM the restore writes, `target_vmid`, not for the source VM.

## Checking a run

- The task's exit status and log, in PVE or through the API; the provider's first line names the run's ID.
- The result file: `status` `ok`, and each disk's `status`, `kind` and `bitmap_granted`.
- `journalctl -t abr-node-helper`: each request, and whether the secrets were handed, gone or expired.
- Nothing left behind on the node: `/run/abr` holds only `mnt` and `nbd-devices.lock`, no `/sys/block/nbd*/pid`, no
  CIFS mount (`mount -t cifs`), no `nbdkit` process.
- Each restored disk is identical to its source, compared by SHA-256 over the source's size:
  `head -c <size> $(pvesm path <volume>) | sha256sum` on block storages, and on a qcow2 disk
  `qemu-img convert -U -O raw` to a scratch file first. A running source keeps changing; compare disks the backup
  found clean, or stop the VM first.

## The node helper's refusals

With the inventory's key, every one of these must fail, with exit code 2 from the helper or a refusal from sshd:

```bash
ssh -i <key> root@<node> id
ssh -i <key> root@<node> 'version; id'
ssh -i <key> root@<node> 'version $(id)'
ssh -i <key> root@<node> 'get-result ../../etc/shadow'
ssh -i <key> root@<node> 'put-run ../x.json'
ssh -i <key> root@<node> 'remove-run backup-*'
ssh -i <key> root@<node> '/usr/bin/perl -T /tmp/x version'
ssh -i <key> -tt root@<node> version
sftp -i <key> root@<node>
ssh -i <key> -N -L 18006:127.0.0.1:8006 root@<node>     # then connect to port 18006: administratively prohibited
```

and `ssh -i <key> root@<node> version` must answer `"restricted":true`. While a run's secrets are on offer, a root
process on the node that is not the run's task, also one named after another VM's task, must get nothing from
`/run/abr/<run>.secrets`, and the helper must log the refusal.

## Through the backup server

Set the cluster up as `doc/ProxmoxBackup.md` in abr-core describes, point the backup server at the package with
`ALTASTOR_PVE_PACKAGE_PATH`, and run jobs and restores with the `abr` CLI. A lab whose SMB share is served from the
backup server's own folder, with the backup server writing that folder as another user than the share's account,
cannot run SMB backups this way as it is: the session folders the backup server creates are not writable for the
share's account. Give the repository a folder of its own inside the share, with default ACLs for both accounts, as
[test/pve/README.md](../test/pve/README.md#notes-on-the-lab) describes, or a share on another machine.

## End-to-end tests

`test/pve/` holds the end-to-end tests: Python scripts that drive the backup server through its `abr` CLI against
the test cluster, the way an administrator would. They make test VMs from a prepared cloud image, write data inside
them, back them up and restore them, boot what was restored and compare checksums taken inside the guest; most cases
also break something on the way, such as a stop, a restart of the backup server or a killed tool. Each storage of the
lab gets a case of its own. [test/pve/README.md](../test/pve/README.md) describes the setup, the cases and how a
restore is checked:

```bash
cd test/pve && ~/abr-core/.venv/bin/python run.py --list
```
