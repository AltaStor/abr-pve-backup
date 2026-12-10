# End-to-end tests on a Proxmox VE cluster

These scripts drive the backup server through its `abr` CLI against a PVE test cluster, the way an administrator
would: they make test VMs, write data inside them, back them up with jobs, restore them as new VMs or in place, boot
what was restored and check inside the guest that it holds what the backup held. Most cases also break something on
the way: a stop, a restart of the backup server, a killed tool, a lost result file, a revoked token.

- [What runs where](#what-runs-where)
- [Setting up](#setting-up)
- [Running](#running)
- [The cases](#the-cases)
- [How a restore is checked](#how-a-restore-is-checked)
- [Notes on the lab](#notes-on-the-lab)

## What runs where

The scripts run on a machine that reaches the backup server's CLI and the nodes over SSH, usually the backup server
itself. They talk to the nodes as root with the root password, to make and remove test VMs and to look at what a run
left behind; the backup server reaches the nodes only through its own key and the node helper, as in production.

| File | What it holds |
| --- | --- |
| `run.py` | The runner: lists, selects and runs cases, and writes the log and the results |
| `lab.py` | The nodes over SSH, the backup server through its CLI, and the run's log |
| `testvm.py` | The test image, test VMs made from it, writes and checksums inside the guest |
| `steps.py` | Steps the cases share: a VM with its job, backups whose kind is checked, checked restores |
| `cases_*.py` | The cases, by topic |
| `lab.example.json` | The lab's description, to copy to `lab.json` |

## Setting up

1. **The cluster.** PVE 9 nodes in one cluster, the storages the config names, and a bridge with DHCP for the test
   VMs. Shared storages (Ceph RBD, iSCSI) let a VM migrate live.
2. **The backup server** with the cluster added as an inventory (`abr inventory add --type proxmox-ve`, see
   `doc/ProxmoxBackup.md` in abr-core) and three repositories: S3, S3 with Object Lock, and SMB. The S3 repositories
   need an access key of their own.
3. **Python 3 with paramiko** on the machine that runs the tests; abr-core's virtual environment has it.
4. **The config.** Copy `lab.example.json` to `lab.json`, which git ignores, and adapt names, addresses and storages.
   `server` holds the commands that stop and start the backup server, for the cases that restart it. `stop` must
   end it as a crash would, its task workers included (SIGKILL to its process group), and return once they are gone:
   a server stopped gracefully finishes its running sessions first, and the cases would not see a lost one.
   `catalog` names the backup server's MongoDB, for `restore-retention`, which moves restore points back in time
   there so that retention finds them expired; it needs pymongo.
5. **The secrets**, in the environment only:

   | Variable | What it is |
   | --- | --- |
   | `PVE_ROOT_PASSWORD` | root@pam on the nodes |
   | `ABR_USER`, `ABR_PASSWORD` | the backup server's account, to sign in again when the CLI's session runs out |
   | `M5_GUEST_PASSWORD` | root in the test image, for its console; needed only to make the image |

6. **The test image**, once:

   ```bash
   run.py --prepare-image
   ```

   It downloads the Debian cloud image, boots it once with cloud-init, which installs the QEMU guest agent, turns
   cloud-init off and powers off, and keeps the disk as `import/abr-m5-debian13.qcow2` on each node's import storage.
   VMs made from it take DHCP on any adapter, by its MAC address.

## Running

```bash
cd test/pve
~/abr-core/.venv/bin/python run.py --list            # the cases and their tags
~/abr-core/.venv/bin/python run.py storage-rbd       # one case
~/abr-core/.venv/bin/python run.py storage backup    # every case of these tags
~/abr-core/.venv/bin/python run.py all
```

Each run writes `run.log`, with every command and its output, and `results.json` to a folder of its own under
`results` of the config. A case passes, fails when a check does not hold, or ends in an error when the lab did not
do what the case needed. `--keep` leaves each case's VMs in place for a look.

A case makes its VMs from the image with VMIDs from `vmids` of the config and names starting with `abr-m5-`, and
removes them at the end; it never removes a VM with another name. Its job, `M5-<case>`, and its restore points stay.
A test VM has a system disk from the image and a data disk of 1 GiB or more, both on the storage under test.

## The cases

| Tag | Case | What it shows |
| --- | --- | --- |
| storage | `storage-<storage>` | For each storage of the config: a full and an incremental of a VM on it, with fleecing there too; the incremental restored to it on the same node, the full to the other node, on the same storage when it is shared |
| backup | `backup-chain` | Full, incremental, incremental with no changes, synthetic full and an incremental on it; the third point, the synthetic full and the last point restored |
| backup, smb | `backup-smb` | A chain on SMB through the backup server, restored to both nodes |
| backup, smb | `backup-encrypted` | An encrypted chain, a new key that starts a full, restores with each key and with a key given by hand after the job is gone |
| backup | `backup-immutable` | A chain on S3 with Object Lock: each point has a lock date and restores; deleting the chain only schedules its points for when their lock ends, and they are not restored meanwhile |
| backup | `backup-stopped` | A stopped VM: a full, then points without changes; vzdump again after a start from the shell, a config edit, a firewall edit and a rollback; the job option that turns the skip off |
| backup | `backup-restart` | A restart loses the bitmaps: the next backup is full with `IncrementalFallbackToFull` |
| backup | `backup-resize-add` | A resized and an added disk are backed up in full, the others incrementally |
| backup, migrate | `backup-migrate` | Live migration on shared storage between backups, there and back; then a stopped VM that moved, which vzdump reads again |
| backup, migrate | `backup-migrate-local` | Live migration that moves local disks to the other node's storage |
| backup | `backup-uefi-tpm` | EFI disk and TPM state; TPM in full every time; the restored VM boots by UEFI |
| backup, control | `backup-refused-in-pve` | vzdump and qmrestore on the `abr` storage from the shell are refused |
| restore | `restore-in-place` | A damaged running VM restored in place keeps its VMID and adapter |
| restore | `restore-stop` | A restore to ZFS on another node, stopped midway, removes its VM and leaves no NBD device |
| restore | `restore-stop-lvmthin` | The same to LVM-thin on the VM's own node, where qemu-server removes the new volumes with LVM within the 5 s PVE gives a stopped task before SIGKILL, and LVM scans the NBD devices |
| restore, control | `restore-retention` | The oldest point restored while retention would remove its segment: retention waits for the restore |
| restore | `restore-concurrent` | One point restored three times at once |
| restore | `restore-many-disks` | A VM with 18 disks |
| restore | `restore-passthrough` | A disk passed through by its path stays as it is in place, and becomes a volume, with a warning, in a new VM |
| restore, throughput | `restore-throughput` | One disk from S3 and from SMB, timed, against `qemu-img` from a raw file |
| control | `control-stop` | A backup stopped from the backup server leaves nothing; the next one is complete |
| control | `control-stop-freeze` | A backup stopped while the guest agent runs a 30 s freeze hook: the provider ends it after the thaw, and no lock, fleecing image, frozen file system or block node in QEMU stays; the next backup completes and restores |
| control | `control-stop-start` | A backup stopped as soon as its task started leaves nothing; the next one completes |
| control | `control-server-restart` | The backup server restarted during a backup registers it when it is back |
| control, restore | `control-server-restart-restore` | The backup server down while PVE completes a restore |
| control | `control-lost-result` | A lost result file fails its session; the next backup is a full and complete |
| control | `control-package-upgrade` | A node with an older package is upgraded before a backup, and PVE's storage commands give no warning about the plugin |
| control, restore | `control-package-install` | Two backups and a restore, each on a node from which the package was just removed: the backup server installs it, and the task starts only once PVE's daemons have the "abr" storage, so none fails with "storage 'abr' does not exist". Removing the package keeps the storage for the other nodes, which the prerm names |
| control, smb | `control-tool-killed` | abr-nbd-tool killed during an incremental to SMB leaves no mount; the next backup holds every change |
| control | `control-provider-killed` | The vzdump task killed during an incremental leaves no device, process or mount, and the backup server repairs what it left on the VM: lock, snapshot access and fleecing images; the next backup, an incremental since the VM keeps its bitmaps, holds every change |
| control | `control-fleecing-leftover` | Fleecing images that a vzdump killed before recording them left on the fleecing storage: the provider removes them before vzdump allocates its own, and the backup completes and restores |
| control, restore | `control-restore-killed` | The restore task killed while PVE copies a disk leaves no device, socket, record or VM: the node helper releases the device and unlocks the VM, which the backup server removes; whatever is left the case removes itself as root, so the lab stays usable |
| control | `control-revoked-token` | A removed API token fails runs clearly; a new setup repairs it |
| control, migrate | `control-ha-migration` | A VM under HA migrated by the HA manager; the next backup holds every change |
| control | `control-no-agent` | A guest whose agent does not answer is backed up crash consistent |
| control | `control-freeze-failed` | A guest whose freeze fails is backed up with a warning, and thawed |
| control | `control-node-unreachable` | A node the backup server cannot reach fails the run with its address; it works again once reachable |
| control | `control-repository-unreachable` | Backups and restores, new and in place, whose node cannot reach the SMB or S3 repository fail before their PVE task starts, naming the node and the cause; the VM keeps running, and the next backup is incremental |

## How a restore is checked

The tests write random blocks to the data disks with `dd` and random files under `/var/lib/abr-m5` on the system
disk, through the guest agent, and before each backup they take the SHA-256 of each whole data disk and of each file
inside the guest. After a restore the restored VM is started, and the same checksums taken inside it must match those
of the backup's point. The data disks carry no file system, so nothing in the guest writes to them between the
checksum and the backup. Most restores also check that the restored VM got an address over DHCP and opens a TCP
connection to `network_probe` of the config. A restored VM is removed once it is checked.

## Notes on the lab

- **Repository stalls.** When the route to the S3 endpoint stalls for longer than the tools wait, a backup fails with
  `curlCode: 28`, by design. The runner runs such a backup once more and lists it under `stalls` in `results.json`, so
  that a lab network hiccup does not hide what a case found.
- **SMB through a share served from the backup server's own folder.** In production the backup server reaches an SMB
  repository over SMB, as the share's account. On a lab where the share is a folder of the backup server's machine, the
  backup server writes that folder directly, as its own user, and the nodes then cannot write in the session folders
  it creates. Give the repository a folder of its own inside the share with default ACLs for both accounts, for
  example `setfacl -m u:<share user>:rwx -m d:u:<share user>:rwx,d:u:<server user>:rwx <folder>`, and register it
  with `--path <folder> --share <share>/<folder>`. The backup server sets each new folder to mode 0750, which masks
  the share account's ACL entry, so something has to give new folders group write again while the tests run, such as
  `find <folder> -type d -user <server user> ! -perm -g=w -exec chmod g+w {} +` in a loop.
- **Cases that run alone.** The cases tagged `control` restart the backup server, remove its API token or block a
  node, so run them in a run of their own. Other cases may run in two runs at once, each with a config whose `vmids`
  do not overlap.
- **Retention's clock guard.** After the backup server was down for more than a day, retention deletes nothing until
  `abr system clock confirm`; `restore-retention` says so instead of passing on nothing.
- **Active fulls.** Jobs get a monthly active full on the 1st; a case run on the 1st may find its first incremental
  turned into a full.
