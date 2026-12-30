# ABR for Proxmox VE: run and result files, version 1

abr-core hands one backup or restore to the Perl provider on a PVE node through a run file, and the provider reports
back through a result file. Both are JSON. This folder fixes their format for the provider in this repository, which
reads run files and writes result files, and for abr-core, which writes run files and reads result files.

- `run.schema.json` and `result.schema.json`: JSON Schema 2020-12, the normative definition.
- `examples/`: a backup and a restore, each with its run file and result file.
- `collect-config.md`, `collection.schema.json` and `report.schema.json`: what the node helper's `collect-config`
  prints for an inventory backup, a tar stream that ends with a manifest, and the node report inside it. They have
  their own document, which also lists the allowlist and the limits.
- `validate.py FILE...`: checks files against the schemas, picking the schema by the `format` field. It needs the
  Python `jsonschema` package (`python3-jsonschema` on Debian).

The provider checks every run file against these rules itself, in `RunFile.pm`, since it runs where no schema validator
is installed. A change to a schema goes with the same change to the provider's checks and to abr-core's writer.

## Files and lifecycle

All files live in `/run/abr` on the node: tmpfs, directory mode 0700, owner root.

| Run | Run file | Result file |
| --- | --- | --- |
| Backup of VM `<vmid>` | `backup-<vmid>.json` | `backup-<vmid>.result.json` |
| Restore of `backup/<vmid>/qemu-<ctime>` | `restore-<vmid>-<ctime>.json` | `restore-<vmid>-<ctime>.result.json` |

These are the names on the storage `abr`, which backup servers of earlier versions share. A backup server with a
storage of its own, `abr-<id>`, adds its name: `backup-<vmid>-abr-<id>.json`, `restore-<vmid>-<ctime>-abr-<id>.json`
and the result files after them, so that the runs of two servers never meet on a node. PVE keeps a VM's dirty bitmaps
per storage, so each server's are its own too.

1. Before a run, abr-core deletes what an earlier run of the same name left behind, after it has registered or
   discarded that run's result.
2. abr-core writes the run file through abr-node-helper (`put-run`), which writes it to a temporary name and renames it,
   so the provider never reads a partial file. The file belongs to root and has mode 0600. It holds no secrets: abr-core
   streams them to the helper (`hand-secrets`), which keeps them in memory for the run's task, see Secrets.
3. abr-core starts the task through the REST API with the token named in `task_user`. If the start fails, it withdraws
   the secrets and deletes the run file.
4. The provider reads the run file at its first call, `backup_init` or `archive_get_guest_config`, checks it, and
   writes the result file with status `running`. It replaces the result file atomically after every step, so abr-core
   can read progress at any time.
5. At the end, in `backup_cleanup` or `restore_vm_cleanup`, the provider writes the final status and deletes the run
   file. After a backup, PVE offers the provider the task log, which it does not keep: abr-core reads the log through
   PVE's API as the task runs.
6. When the task has ended, abr-core reads the result file through the helper (`get-result`), checks that its `run_id`
   is the run it started, takes the task's exit status from the API, and deletes the result file and any run file left
   over (`remove-run`), with the copy of the task log that earlier packages kept. A run
   the provider refused leaves its run file behind, and an old result file may still carry the previous run's ID.

To stop a backup, abr-core has the helper write `backup-<vmid>.stop`, or `backup-<vmid>-abr-<id>.stop` (`stop-run`), which holds the run's ID and a
newline. The provider fails the backup at its next step when the file names its run, so that vzdump cleans up after
itself; `put-run` and `remove-run` remove the file.

## Checks the provider makes

The provider refuses the run with a clear task error when any check fails:

- the file is a regular file owned by root, with no permissions for group or others;
- `format` is `abr-pve-run`, `version` is 1 and `kind` matches the call;
- `expires` has not passed. abr-core sets it a few minutes after it writes the file;
- `task_user` is the user in the task's UPID. PVE names a task's worker process `task UPID:<node>:...:<type>:<id>:<user>:`,
  so the provider knows which user started it. A task started in the GUI, by a PVE backup job or from the node's shell
  (`root@pam`) is refused, even when it finds a valid run file. Hand tests from the shell set `task_user` to `root@pam`;
- `storage` is the storage the task uses;
- for a backup, `vmid` is the task's VM, and the vzdump task backs up only that VM. For a restore, `archive` is the
  volume being restored and `target_vmid` is the task's VM;
- every value matches the schema's pattern. Under pvedaemon the provider runs in Perl taint mode, and the pattern
  match is how a value becomes usable in a command or in a value returned to PVE.

Readers ignore fields they do not know, while writers produce documents that pass the strict schemas. A change that an
older provider cannot safely ignore raises `version`, and a provider refuses versions it does not read.

## Run file

| Field | Kind | Meaning |
| --- | --- | --- |
| `format`, `version`, `kind` | both | `abr-pve-run`, 1, and `backup` or `restore` |
| `run_id` | both | abr-core's ID of the run, repeated in the result file and the task log |
| `created`, `expires` | both | UTC, `YYYY-MM-DDTHH:MM:SSZ` |
| `task_user` | both | The PVE user or API token abr-core starts tasks as, such as `abr@pve!abr-core` |
| `storage` | both | ID of the abr storage in PVE: the shared `abr`, or the backup server's own `abr-<id>`, whose name the run's files carry |
| `repository` | both | Where the backups are, see below |
| `secrets` | both | `key` (encryption key), `secret_key` (S3), `smb_password`; all optional. abr-core leaves `secrets` out, and the provider takes them from the node helper; an empty object means the run has none |
| `vmid` | backup | The VM to back up |
| `options` | backup | `compression` (0–22), `immutability` (`mode` with `retention_days` or `retention_till`), `bwlimit` (MiB/s per disk), `parallel_disks`, `fleecing_storage` (see below) |
| `disks.<device>` | backup | `name` of the new backup, `bitmap` to ask PVE for (`use`, `new` or `none`), and optionally `size` in bytes and `progress_timeout`, see below |
| `archive` | restore | The restored volume without the storage ID, `backup/<vmid>/qemu-<ctime>` |
| `target_vmid` | restore | The VM the task restores to |
| `guest_config`, `firewall_config` | restore | The texts the backup's result file reported; `firewall_config` may be null. abr-core may change the guest config for the restore, see below |
| `disks.<device>` | restore | `size` in bytes, `chain`: backup names with the full first and the newest last, and optionally `index_digests`, see below |

**Devices.** Disks are keyed by the QEMU drive ID that PVE uses as the NBD export name: `drive-<config key>`, such as
`drive-scsi0` or `drive-efidisk0`, and `drive-tpmstate0-backup` for the TPM state. A backup run file lists every disk
PVE backs up: all disk keys of the VM config except CD-ROMs, cloud-init drives and disks with `backup=0`.

- A disk that PVE offers but the run file lacks fails the backup, since the VM changed after abr-core read its config.
- A disk in the run file that PVE does not offer becomes a warning in the result.
- A `size` that differs from the one PVE reports turns `use` into `new`, with a warning.

**Bitmaps.** `use` gives an incremental when PVE still has the disk's bitmap and a full otherwise; `new` always gives a
full and starts a new bitmap; `none` gives a full without a bitmap. abr-core asks for `new` when an active full is due,
the encryption settings changed, or the previous run of the VM was not registered. The TPM state always gets `new`,
because PVE attaches it only for the backup.

**Progress timeout.** A disk may take as long as it needs while its backup gets on. abr-nbd-tool prints a line for each
percent, and when it has printed none for `progress_timeout` seconds, the provider ends it, first with SIGTERM and a
minute later with SIGKILL. The disk fails, the others are stopped, and vzdump cleans up as after any failure. abr-core
gives a large disk more time, since a percent of it takes a slow storage longer. Without the field, and with a
provider before 1.0.31, a tool that hangs holds the VM's backup until someone stops it.

**Fleecing storage.** abr-core starts vzdump with fleecing images on a storage for VM disks and names that storage
in `fleecing_storage`. qemu-server records a backup's images `vm-<vmid>-fleece-<n>` in the VM's config only after it
has allocated all of them, and frees only recorded images before the next backup, so a task killed in between leaves
images whose names make every later backup of the VM fail. Before vzdump allocates the images of the run, while the
VM is locked for the backup, the provider frees the images of the VM on that storage that the VM's config neither
records nor uses, and logs each one. An image that stays is a warning in the result. Without `fleecing_storage` the
provider looks for none.

**Restore chains.** A chain entry is a backup name below `repository.path`, or a path of names, such as
`<session>/<name>`, when the backups of a disk lie in the folders of several sessions. Each disk has a chain of its
own, which starts at its newest full backup, since one session may hold full backups of some disks and incrementals of
others.

**Index digests.** `index_digests` holds, for each backup of `chain` in its order, the `index_digest` that abr-nbd-tool
reported when it wrote the backup, or null when abr-core has none recorded. nbdkit-abr-plugin compares them with the
indexes it opens, and refuses the disk before PVE reads any of it when one differs: the index was changed, or the files
of another backup took the place of the right ones. A provider before 1.0.30 ignores the field.

**Guest config of a restore.** PVE restores the VM from the guest config the provider returns, so abr-core changes it
for the restore it starts: the `name` of a new VM, the bridge and `link_down` of each `net<N>` line, and the storage of
each disk in its `#qmdump#map:<key>:<device>:<storage>:<format>:` line. PVE allocates each disk on the storage of its
map line, when the restore task has no `storage` parameter.

**Repository.**

| `mode` | `folder` | `path` | Other fields |
| --- | --- | --- | --- |
| `s3` | Bucket | Prefix | `s3`: `endpoint`, `region`, `access_key`, `path_style`, `verify_tls`, and for a restore `read_threads` and `read_ahead`, which nbdkit-abr-plugin reads the chains with; `secrets.secret_key` |
| `file` with `smb` | Folder inside the share, empty for its root | Subfolder | `smb`: `share` (`//server/share`), `username`, `domain`, `version`, `seal`; `secrets.smb_password` |
| `file` without `smb` | Absolute folder on the node, for a mount the admin made, and for tests | Subfolder | none |

Paths are slash-separated segments that may not be empty, `.` or `..`, or start with a dot, a space or a dash.

## Result file

| Field | Kind | Meaning |
| --- | --- | --- |
| `format`, `version`, `kind` | both | `abr-pve-result`, 1, and the run's kind |
| `run_id`, `storage` | both | From the run file |
| `upid`, `node` | both | The task's UPID and node |
| `provider_version` | both | Version of the abr-pve-backup package |
| `status` | both | `running`, then `ok` or `error` |
| `error`, `warnings` | both | The provider's error message or null, and its warnings |
| `started`, `finished` | both | UTC; `finished` is null while the run lasts |
| `vmid`, `archive` | backup | The VM, and the restore point's volume name without the storage ID |
| `guest_config`, `firewall_config` | backup | The texts PVE handed to the backup, null until `backup_vm` runs. `guest_config` includes PVE's `#qmdump#map` lines; abr-core stores both in the manifest and returns them in restore files. |
| `disks.<device>` | backup | `name`, `size` as PVE reported it, `bitmap_requested`, `bitmap_granted` (`reuse`, `new` or `none`), `bitmap_name`, `kind` (`full` or `incremental`), `status` (`pending`, `running`, `ok`, `error`), `error`, `stopped_by`, `started`, `finished`, and `tool`: the utility's `--json` result document |
| `archive`, `target_vmid` | restore | From the restore file |
| `disks.<device>` | restore | `size`, `status` (`pending`, `serving`, `released`, `error`), `nbd_device`, `error`, `started`, `finished` |

How abr-core reads it:

- **Backup:** it registers the restore point only when the task's exit status is OK and the result's `status` is `ok`.
  Each disk's `kind` tells full from incremental. `bitmap_requested` `use` with `bitmap_granted` `new` means PVE had
  lost the bitmap, and abr-core records the full with reason `IncrementalFallbackToFull`.
- **A disk failed:** it stops the disks beside it, and those after it never start. They have `status` `error` too, with
  `stopped_by` naming the disk that failed. The result's `error` names only the disks that failed themselves, and
  abr-core reports each of the others as a warning.
- **Provider died:** a result still `running` after the task ended means the provider died, so the run failed.
- **Restore:** the task's exit status alone tells whether the restore succeeded, since PVE does not tell the provider
  whether a disk's copy succeeded. The result adds which disks were served and the provider's own errors. A restore
  that ended before all disks were served reports `error`.
- **Restore task killed:** a result whose disks are still `serving` after the task ended means the task died before
  the provider could release them. Before abr-core deletes the files of a restore that did not succeed, it has the
  helper release what such a task left (`clean-restore`): the run's NBD devices, their nbdkit, and the lock `create`
  of the target VM.
- **Failed restore to a new VMID:** abr-core destroys the target VM afterwards. PVE leaves an empty VM config behind
  ("VM state is NOT cleaned up"), even when the provider refused the restore file. A refused restore with `force`
  leaves the existing VM untouched, because the provider refuses before PVE deletes anything.

## Secrets

- abr-core leaves `secrets` out of the run file. The node helper keeps them in memory and offers them on the socket
  `/run/abr/<name>.secrets`, root only; the provider connects from the task, writes the run's `run_id` and a newline,
  and reads one JSON line, `{"run_id": ..., "secrets": {...}}`. The helper answers only the run's task, once. The
  offer ends when the run file expires or is removed, and once abr-core's SSH channel is closed, as by its restart, it
  stands only while the run's task runs; the abr-pve-backup README has the details.
  A run file that carries `secrets` itself, as hand tests write it, is read as it is, and `{}` means the run has none.
- Secrets appear only under `secrets`. The provider never copies them into the result file, the task log, a command
  line or its own logs.
- `key` and `secret_key`, and the S3 `access_key` of the repository, reach `abr-nbd-tool` through `--stdin-keys` as
  `key=`, `secret-key=` and `access-key=` lines. The nbdkit plugin reads each from a pipe of its own, as `key=-<fd>`,
  `secret-key=-<fd>` and `access-key=-<fd>`; nbdkit drops a trailing newline. The access key is no secret and stays in
  the run file, but any local user could read it on a command line.
- `smb_password` reaches `mount.cifs` through a pipe named by `PASSWD_FD`, written without a trailing newline.
  mount.cifs 7.4 reads to the end of the pipe and keeps a newline as part of the password.

## SMB repositories

The provider starts every tool and nbdkit process on an SMB repository like this:

```
PASSWD_FD=<fd> unshare --mount -- bash -c \
    'fd=$1; mount -t cifs "$2" "$3" -o "$4" || exit 32; eval "exec $fd<&-"; shift 4; exec "$@"' \
    abr-mount <fd> //server/share /run/abr/mnt username=<user>[,domain=<domain>][,vers=<version>][,seal],nosharesock,noperm,dir_mode=0700,file_mode=0600[,ro] \
    abr-nbd-tool backup --mode file --folder /run/abr/mnt/<folder> --path <path> ...
```

- **One mount point:** every process mounts the share at `/run/abr/mnt` in its own mount namespace, so concurrent runs
  do not collide and need no folders of their own. The host never sees the mounts.
- **Values as arguments:** the share, mount point and options are separate arguments, never part of the script text.
  The patterns for user and domain exclude commas, which would add mount options.
- **bash:** bash runs the wrapper, because dash redirects only descriptors 0 to 9, and the password pipe's descriptor
  in a pvedaemon worker is above 9.
- **Exit code 32:** the mount failed. The provider reports `mounting //server/share failed: mount error(13): Permission
  denied` instead of the command line.
- **`nosharesock`:** without it, all mounts of the same server and user share one TCP connection and SMB session, even
  across namespaces. With it, each process has its own. Two parallel 1 GiB streams went from 960 to 1247 MiB/s for
  writes and from 1315 to 1776 MiB/s for reads.
- **`dir_mode=0700,file_mode=0600`:** without them CIFS shows every folder as 0755, and backuplib refuses a
  repository folder that is more open than 0750.
- **`ro` for restores:** nbdkit only reads, and the mount covers the whole share with other VMs' backups, so a restore
  mounts it read-only. backuplib's restore path writes nothing to the repository: no lock, temp or cache files, and
  restores never pass `--create-folder`.
- **Cleanup:** the mount lives as long as any process in its namespace. `exec` keeps the tool the only process there,
  so the mount goes with it: a stopped backup task kills the tool, which runs in the task's process group, and a
  restore's nbdkit ends when the provider stops it after detaching its device, or with the task's process.

## Commands the provider runs

These are the command lines the provider builds from the run file.

Backup, one process per disk, `--type incremental` when PVE granted `reuse`:

```
abr-nbd-tool backup --json --stdin-keys --nbd <nbd-path> --export <device> --discard \
    --mode <mode> --folder <folder> [--path <path>] --create-folder --name <name> -c <compression> \
    [--type incremental --change-id <bitmap-name>] [--immutable <mode> (--retention <days> | --retention-till <time>)] \
    [--endpoint <url>] [--region <region>] [--access-key <key>] [--path-style] [--no-verify-tls] [--bwlimit <MiB/s>]
```

Restore, one nbdkit process per disk, attached as a kernel NBD device because qemu-server rejects NBD URIs:

```
nbdkit -f -r -U <socket> -P <pidfile> --exit-with-parent /usr/lib/abr/nbdkit-abr-plugin.so \
    folder=<folder> [path=<path>] chain=<name>,<name>,... [index-digest=<digest>,-,...] [key=-<fd>] \
    [mode=s3 endpoint=<url> region=<region> access-key=<key> secret-key=-<fd> path-style=<bool> verify-tls=<bool>]
nbd-client -u <socket> /dev/nbdN -readonly
```

The provider returns `/dev/nbdN` as `qemu-img-path`. When the disk is done, it runs `nbd-client -d`, stops nbdkit,
killing it when it has not ended within 2 s, and in `restore_vm_cleanup` it releases anything PVE did not clean up.
nbdkit runs in a process group of its own, so that a stop of the task, which signals the task's process group, leaves
it serving the reads the kernel has sent it until the device is detached.
While a device is attached, `/run/abr/nbd/nbdN.json` names its owner, so that abr-node-helper's `clean-restore` can
release it when the task is killed before it detaches the device:

```json
{"device": "/dev/nbd0", "run": "restore-9002-1795467995", "upid": "UPID:node1:...:qmrestore:9010:abr@pve!...:",
 "socket": "/run/abr/restore-1001035-drive-scsi0.sock", "pidfile": "/run/abr/restore-1001035-drive-scsi0.pid",
 "nbd_pid": 1001040}
```

`nbd_pid` is the `nbd-client` process that attaches the device, which the kernel names in `/sys/block/nbdN/pid`;
the record names it before a stop can interrupt the attach, and it is null only until `nbd-client` has started.
