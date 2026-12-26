# abr-pve-backup

The AltaStor backup provider for Proxmox VE 9: a storage plugin and a backup
provider for PVE's Backup Provider API, and the package that installs them on
every node of a cluster together with the binaries they run.

abr-core drives every backup and restore. It writes a run file for the task to
`/run/abr` through the node helper over SSH, has the helper offer the run's
secrets to the task, and starts the task through PVE's REST API; the provider
reads the run file, takes the secrets and does the work on the node:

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
                  NbdDevice.pm  free kernel NBD devices for restores, each with a record of its owner while attached
                  Fleecing.pm   frees the fleecing images an interrupted backup left behind
src/abr-node-helper
                  the node helper: the only command abr-core's SSH key runs on a node
formats/          the run and result files: JSON schemas, examples and the format description
abr-disk-tools/   submodule: abr-nbd-tool and nbdkit-abr-plugin, built into the package
package/          the package: its control template, maintainer scripts, copyright, third-party notices and the
                  script that puts it together
t/                the unit tests; t/lib stands in for the PVE modules they touch, t/bin for the binaries
doc/testing.md    what to test where: the unit tests, the binaries' own tests, and runs on a PVE node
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
- `abr-nbd-tool` and `nbdkit-abr-plugin.so` in `/usr/lib/abr`, and the node helper's copy that abr-core takes into
  `/etc/pve`, `abr-node-helper`;
- `/usr/lib/modules-load.d/abr-pve-backup.conf`, which loads the `nbd` kernel module at boot for restores, and
  `/usr/lib/modprobe.d/abr-pve-backup.conf`, which gives it 64 devices instead of 16, one for each restore running at
  once;
- the copyright, the third-party notices and their licences in `/usr/share/doc/abr-pve-backup`.

It depends on nbdkit, nbd-client and cifs-utils from Debian, and on PVE 9's pve-manager and storage library.
Installing it loads the `nbd` module. PVE's daemons (pvedaemon, pveproxy, pvestatd, pvescheduler) load the storage
plugin when pve-manager's trigger on `/usr/share/perl5/PVE` reloads them once dpkg is done, as for any package that
puts files there; running tasks go on. Every node of a cluster needs the package before a storage of type "abr" is
added, and the storages of that type have to go before the package does, or PVE warns about the unknown storage type on every command.

**Removing it.** `apt-get remove abr-pve-backup` on a node runs the package's prerm, which takes the storages of type
"abr" out of `/etc/pve/storage.cfg` when no other node of the cluster has the package: the shared "abr" of backup
servers of earlier versions and each backup server's own, `abr-<id>`. A node with the package lists a storage of type
"abr", which only a node with the plugin can. A node that still has the package keeps the storages for the cluster, as
does a node that does not answer, and the prerm names them. Until the storages go with the last of them, PVE on the nodes
without the package warns "unsupported type 'abr'" on every command: the warning comes when PVE reads the file, so
limiting the storage to some nodes would not silence it. An upgrade leaves the storage alone, and a failure never stops
the removal; the prerm then gives `pvesm remove <name>`, which removes a storage by hand. A purge also removes the logs
in `/var/log/abr`, where the logs of restores older than 30 days go anyway, with systemd's daily clean-up of temporary
files. To remove AltaStor from a cluster, remove the package from every node; what else stays on the
cluster, and how to remove it, is in abr-core's `doc/ProxmoxBackup.md`.

The binaries load OpenSSL, curl and zlib from Debian, so their security fixes reach the nodes with Debian's updates;
the package depends on those libraries as `dpkg-shlibdeps` finds them. The AWS SDK, s2n-tls and CRC32C are linked in
statically, as vcpkg and abr-backup-lib build them, so a fix in one of those needs a new build of the package.

## The node helper

`src/abr-node-helper` is the only command abr-core's SSH key may run on a node. abr-core writes it to
`/etc/pve/priv/abr-node-helper`, on PVE's cluster file system, and installs its key in root's shared `authorized_keys`
as

```
from="<abr-core>",restrict,command="/usr/bin/perl -T /etc/pve/priv/abr-node-helper" ssh-ed25519 ... altastor-inventory:<id>
```

so sshd runs the helper whatever the client asks for, with the request in `SSH_ORIGINAL_COMMAND`: no shell, no SFTP,
no forwarding. In `/etc/pve` the helper is on every node at once, before the package and on nodes that join the cluster
later, so the key can install the package there. The package carries the copy abr-core takes it from, in
`/usr/lib/abr`; the helper's `$VERSION` is the provider's.

| Command | What it does |
| --- | --- |
| `version` | The helper's version, the installed package's, and whether sshd runs it as the forced command |
| `package-status VERSION` | Whether the installed package is `VERSION` or newer, compared as dpkg does, see below |
| `install-package` | Installs the package on standard input with `apt-get`, only `abr-pve-backup` for the node's architecture, and answers once PVE's daemons have loaded it, with those that ended in their reload started again |
| `remove-package` | Takes back the package a failed setup installed: purges it and the dependencies only it needed, which its removal leaves unneeded; refused while the cluster has a storage of type `abr` |
| `put-run NAME` | Writes the run file on standard input to `/run/abr/NAME`, mode 0600, by a rename |
| `get-result NAME` | Prints `/run/abr/NAME`, a result file; exit code 3 when there is none |
| `remove-run BASE` | Removes `BASE.json`, `BASE.result.json`, `BASE.log` and `BASE.stop` |
| `stop-run BASE RUN` | Asks the provider to stop the backup run `RUN`, see below |
| `clean-backup BASE [freeze]` | Repairs what the backup's task left on its VM when it was killed, see below |
| `clean-restore BASE` | Releases what the restore's task left behind when it was killed, see below |
| `hand-secrets BASE` | Keeps the run's secrets and hands them once to its task, see below |
| `check-repository` | Whether this node reaches the repository on standard input, with its secrets, see below |
| `nbd-devices` | `nbds_max` of the `nbd` module and how many devices are in use |
| `cluster-info` | `/etc/pve/.members`, each member's `ssh_known_hosts` and `pveproxy-ssl.pem`, the root CA, the node's public SSH host keys; a node that is not in a cluster is the only member |
| `remove-token INVENTORY` | Removes the inventory's token `abr@pve!altastor-<id>` with `pveum` |
| `remove-key INVENTORY` | Removes the line marked `altastor-inventory:<id>` from the shared `authorized_keys` |
| `update-helper` | Replaces the helper with the script on standard input, which must compile and answer `version` first; the old one stays as `abr-node-helper.previous` |
| `collect-config PART` | Streams the configuration of the cluster (`cluster`) or of this node (`node`) as a tar that ends with its manifest, for an inventory backup, see below |
| `ensure-storage NAME` | Adds the storage of one backup server, `abr-<id>` of type abr for backups only, when the cluster lacks it |
| `remove-storage NAME` | Removes such a storage; the shared "abr" goes only with the package |

Names are run names (`backup-<vmid>`, `restore-<vmid>-<ctime>`, with `-abr-<id>` after them for a server's own
storage), storage names (`abr-<id>`) and inventory IDs, checked by pattern; input on
standard input has a size limit; anything else is refused with exit code 2. The helper runs in taint mode with a fixed
`PATH`, and logs every request it grants or refuses to syslog as `abr-node-helper` (`journalctl -t abr-node-helper`).

**PVE's daemons after an install.** pve-manager's trigger reloads PVE's daemons once dpkg is done, and the reload is
graceful: pvedaemon and pveproxy start new workers, which load the storage plugin, and send TERM to the old ones 5 s
later. Until then an old worker still takes new connections, and a stopping worker of pvedaemon still answers the
requests that come on the connections it holds. A vzdump or a restore that reaches such a worker runs without the
storage and fails with "storage 'abr' does not exist", or runs the earlier version's modules after an upgrade.
`install-package` therefore answers only once no worker of pvedaemon or pveproxy started before the storage plugin
was put in place and no stopping worker of pvedaemon remains, as `/proc` shows them. A stopping worker of pveproxy is
not waited for: it takes no new connections, passes the protected requests to pvedaemon, and may serve a console for
hours. `package-status` waits the same way for a current package, as when a backup of another VM has just installed
it on the node. The wait ends at the latest 60 s after the plugin was put in place, and workers that are still there
then are named in the answer as `old_workers` and in the syslog. A request to PVE's API, such as the storage's
status, could not tell whether the next one reaches a new worker.

A daemon that gets a second reload within moments of the first, as from logrotate, ends by the signal. systemd takes
that for a normal end and does not start it again, so without pveproxy the node's API and web console stay down.
`install-package` notes which of pvedaemon, pvestatd, pveproxy, spiceproxy and pvescheduler run before the install, and
starts those that ended. The answer names them as `started_services`, and as `stopped_services` those that did not start
again. A daemon that did not run before is left as it was. `remove-package`, whose removal causes the same reload, does
the same.

**The secrets of a run.** abr-core leaves the secrets out of the run file. It runs `hand-secrets BASE` and writes them
on its standard input as one JSON line, `{"key": ..., "secret_key": ..., "smb_password": ...}`, keeping the SSH
channel open. The helper locks its memory, listens on `/run/abr/BASE.secrets`, root only, and says `{"state":"ready"}`.
The provider connects from the task, writes the run's ID and a newline, and reads
`{"run_id": ..., "secrets": {...}}`. The helper answers only a process that is the task the run file names: it checks
the peer's credentials (`SO_PEERCRED`), that it runs as root, and that its process name is the UPID of a task on this
node of the run's type (`vzdump` or `qmrestore`), VM (`vmid`, or `target_vmid` for a restore) and `task_user`, and that
it asks for the run's ID. Anyone else gets nothing and the offer stands. After the hand-off the helper says
`{"state":"handed"}` and ends; it ends with `expired` at the run file's `expires`, an hour after the start at the
latest, and with `gone` when the run file is removed or a new offer for the run takes its place. It removes its socket
in each case. The task runs in PVE without abr-core and may wait for vzdump's lock while abr-core restarts, so the
helper keeps the secrets when the channel closes, but from then on only for as long as the run's task runs on the node:
it looks every 5 s and ends with `gone` once the task has ended, or when none has started within 15 s. The task keeps
the secrets in memory for as long as it runs, because a restore reads its restore file in two provider objects:
qemu-server makes one to check the guest config and another to restore the disks.

**The repository of a run.** Before it changes anything for a run, abr-core runs `check-repository` with one JSON
line on standard input, `{"repository": ..., "secrets": ...}`: the repository as the run file names it, which passes
the provider's own checks, and the secrets as `hand-secrets` takes them. The package's `Check.pm` opens the repository
as the run would, with `abr-nbd-tool info`, which writes nothing: it asks for the S3 bucket and its Object Lock
settings with the secret key, or mounts the SMB share read-only in a private mount namespace with the run's account
and options and opens its top folder, since the folders of the run may not exist before its first backup. The answer
is `{"reachable": true}`, or `{"reachable": false, "reason": ...}` with the reason the run itself would give, such as
"mounting //server/share failed: mount error(115): ...". A repository that does not answer within 90 s is not
reachable either. abr-core then fails the run before vzdump freezes the guest and makes its fleecing images, and
before a restore stops the VM it replaces or creates a new one.

**What a killed restore leaves.** A restore task killed outright, by the OOM killer or `kill -9`, runs none of the
provider's cleanup: its NBD devices stay attached to an nbdkit that is gone, and its VM stays locked `create`, which
abr-core's token cannot remove, since only root may skip a lock. The provider therefore records each device it
attaches in `/run/abr/nbd/nbdN.json`, under the lock it picks devices with, before `nbd-client` runs: the run, the
task's UPID, nbdkit's socket and pidfile, and the process the kernel names for the device once it is attached. After a
restore that did not succeed, abr-core runs `clean-restore BASE`. Under the same lock the helper detaches each device
of the run whose task no longer runs, provided the kernel still names the recorded process for it, so that a device
attached anew since is left alone. It kills an nbdkit of the run that still runs and removes its socket and pidfile.
Then it runs `qm unlock` on the run's VM if it is locked `create` and no task works on it, and abr-core removes the
VM or puts its configuration back. The answer names what was released and what was kept, and why.

**What a stopped restore leaves.** PVE stops a task with SIGTERM to its process group and SIGKILL 5 s later, and
qemu-server's restore dies on the SIGTERM wherever it is, then cleans up. nbdkit runs in a process group of its own, so
that the stop does not end it while the kernel still sends it reads: an NBD device whose server is gone keeps those
reads pending until it is detached, and every LVM command on the node, which scans all block devices, waits for them.
The provider detaches the device first and then gives nbdkit 2 s to end, so that qemu-server can still remove the new
volumes before the SIGKILL. An attach that the stop interrupts after `nbd-client` attached the device detaches it again;
the device's record names the `nbd-client` process before the stop can come, so a device that does not detach is still
released by `clean-restore`. A cleanup that takes longer than 5 s ends as a killed task does, and `clean-restore`
releases what it leaves.

**What a stopped backup leaves.** PVE stops a task with SIGTERM to its process group and SIGKILL 5 s later. vzdump
dies on the SIGTERM in most places and cleans up, but it takes the SIGTERM for a failed step in others, the guest
agent's freeze among them, and goes on until the SIGKILL ends it before its clean-up: the VM keeps the lock `backup`,
QEMU keeps the snapshot access with the fleecing images, and a guest whose freeze was under way stays frozen once its
agent has done the freeze. Every later backup of the VM then fails with "VM is locked (backup)". abr-core therefore
stops a backup through the provider: `stop-run BASE RUN` writes `/run/abr/BASE.stop` with the run's ID, and the
provider fails the backup at its next step, in `backup_init`, the bitmap query or `backup_vm`, which stops the running
tools at once. A stop during the freeze takes effect when vzdump calls `backup_vm`, right after the thaw. vzdump's own
error path then thaws the guest, tears down the snapshot access, frees the fleecing images and unlocks the VM. A stop
file of another run, which an earlier session left, stops nothing, and `put-run` removes it. abr-core stops the task
through PVE only when vzdump still waits for its global lock, when the helper cannot write the stop file, or when the
provider has not ended the task 5 minutes after the stop, and never while the guest freezes.

**What a killed backup leaves.** After a backup task that ended killed, by that last resort or by anyone else, abr-core
runs `clean-backup BASE`, with `freeze` when the task asked the guest agent for a freeze. The helper reads the abr and
fleecing storages from the run file and refuses to act while a task works on the VM, or a vzdump task of several VMs,
which may back it up, runs on the node; abr-core asks only after a task that had started on the VM. The repair is the
package's `Leftovers.pm`, with qemu-server's own functions, in the order of vzdump's error path: it stops the NBD server
and tears down the snapshot access in QEMU, detaches and frees the recorded fleecing images and frees unrecorded ones by
name, thaws the guest once its agent answers, for up to 5 minutes while the agent still runs a freeze hook, stops a VM
that vzdump started for the backup and that never ran, and removes the lock last. It acts only on a VM that still has
the lock `backup`, which no other task can take while it stays, and keeps that lock while QEMU holds the snapshot access
or a fleecing image. The answer lists what was done and what stays, each with the command that clears it, and abr-core
puts what stays into the session's message.

**What an interrupted backup leaves.** qemu-server allocates a backup's fleecing images `vm-<vmid>-fleece-<n>` one
after another and records them in the VM's config only when all of them exist, and the next backup frees only the
recorded ones. A vzdump task killed in between leaves images that nothing frees, and their names make every later
backup of the VM fail with `lvcreate ... already exists`, also of a new VM that gets the same VMID. abr-core names the
fleecing storage in the run file, and before vzdump allocates the images of the run, while the VM is locked for the
backup, the provider frees the VM's images on that storage that the VM's config neither records nor uses. An image
that stays is a warning in the task log and the result.

**LVM and NBD devices.** Current pve-manager sets LVM's `global_filter` to reject `/dev/nbd*` on new installations
only; a node installed with an earlier release keeps a filter that lets LVM scan NBD devices, so that a device left by
a killed restore makes every LVM command on the node wait until `clean-restore` releases it. Installing the package
therefore rewrites PVE's earlier default, `["r|/dev/zd.*|","r|/dev/rbd.*|"]`, to the current one with
`"r|/dev/nbd.*|"` added, as pve-manager updates its own filter: the old line stays commented out, the old file is kept
as `lvm.conf.abr-pve-backup`, and an `lvm.conf` that does not validate afterwards is put back. A filter that already
rejects NBD devices stays as it is, and so does any other filter, with a warning that names the entry to add.

**The configuration for an inventory backup.** `collect-config cluster` and `collect-config node` stream a tar of
regular files and links that ends with `manifest.json`, as [formats/collect-config.md](formats/collect-config.md)
fixes it; abr-core checks the stream, builds the backup and encrypts it. The cluster part holds `config.db` and its
WAL, read as plain files in the order database, WAL, database and taken only when the two reads of the database are
equal and the WAL did not start again meanwhile (ten tries), the files of `/etc/pve` and the corosync key and
configuration. The node part holds the files of a fixed allowlist, each marked `restore` or `reference`, and a
report of what read-only commands such as `pveversion -v`, `lsblk -J -O` and `zpool status` print, with the local
accounts. The helper only reads: it writes no file, not even a temporary one, opens no database through SQLite,
follows no link and logs no content. A part has limits of size and time, and a file over the limit is listed rather
than cut.

**Updates.** abr-core compares the helper in its package with the one in `/etc/pve` before each run and runs
`update-helper` with a newer one. A command that is running keeps its code, since Perl compiles the script when it
starts. A broken helper never replaces a working one; should the helper be lost, setting the cluster up again with the
root password writes it anew.

**What it does not protect against.** Root on the node, which can read the secrets in the processes that use them.
And a package is not signed: whoever holds abr-core's key can have a crafted `abr-pve-backup` package installed, and so
run code as root.

## Tests

```bash
make test
```

runs the unit tests in `t/` under Perl's taint checks, as pvedaemon runs the
provider. They need only Perl's core modules, not PVE: the provider is called in
the order vzdump and a restore call it, with stand-ins for `abr-nbd-tool` and
nbdkit that record what they were given. [doc/testing.md](doc/testing.md) has the
binaries' own tests and how to test on a node of a PVE cluster.
