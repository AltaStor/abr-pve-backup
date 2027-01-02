# Changelog

All notable changes to `abr-pve-backup` are recorded here.

## Unreleased

### Added

- A restore compares the index of each backup in the chain with the SHA-256
  that `abr-nbd-tool` reported when it wrote the backup. The run file of a
  restore may name them as `index_digests`, the provider hands them to
  `nbdkit-abr-plugin`, and a disk whose index was changed, or replaced by that of
  another backup, is refused before PVE reads any of it. Such a restore ended
  well before and wrote wrong data. Points of earlier versions have no digest and
  are restored as before. The package takes abr-disk-tools 0cb84a5.
- The task log of a backup says how much each disk is going to read before its
  progress starts, as `drive-scsi0: Data to read: N bytes in M range(s)`: the
  dirty blocks of an incremental, or the data of a full. The package takes
  abr-disk-tools a001393.

### Changed

- Restores and file-level restores from S3 take fewer requests: stored blocks
  that lie next to each other are read with one request of up to 4 MiB, where
  each was a request of its own, often for 40 to 60 KiB. Reading a disk through
  nbdkit over a link of 56 ms took 7 s in place of 24 s in the lab, and 15 s in
  place of 30 s in the mode of file-level restores. `verify` and synthetic fulls
  on S3 gain by the same. The package takes abr-disk-tools b681836.
- `abr-nbd-tool` names the reason the system gives, such as `Permission denied`,
  when it cannot open, read or write a local disk or file. Backups and restores
  through PVE work as before. The package takes abr-disk-tools 1d8ae4a.

### Fixed

- A backup to S3 or a restore from it failed when the storage was busy or out of
  reach for a few seconds. Reads and uploads are now tried again for about 45
  seconds: with an outage of 20 seconds in the lab both went on, and the data was
  the same. When the storage stays down, the task fails after that time. The
  package takes abr-disk-tools 1fdfd47.
- A backup whose `abr-nbd-tool` hung, as on a share or a VM disk that no longer
  answers, never ended by itself and kept the VM locked and its fleecing images in
  place. The run file may now name a `progress_timeout` for each disk, and a tool
  that reports no progress for so long is ended. The disk fails with how far it
  got, and vzdump cleans up. Needs a backup server that sends the field.
- A tool that did not end when another disk of the VM had failed is killed after
  60 seconds, as after a stop. One that a share of the node holds even then is no
  longer waited for.
- A backup to a slow share could be silent for minutes at the end of a disk, while
  the node sent what it had kept in memory. The backup is now sent while it is
  written, and at most 64 MiB are left for the end, so the new limit does not stop
  such a disk. The package takes abr-disk-tools d7ba048.
- A backup whose index claims more records than its file holds is refused before
  memory is taken for them, which could be up to 128 GiB of the node. The same goes
  for an index that was only made longer, as a sparse file. The package takes
  abr-disk-tools 7cccb8d.

## v26.12 (2026-12-25)

The first release, with AltaStor Backup & Replication 26.12. The package's own
version is 1.0.29. The backup server installs it on the nodes of a Proxmox VE 9
cluster.

### Added

- Each backup server has a storage of its own, `abr-<id>`, since PVE keeps
  a VM's dirty bitmaps per storage: backup servers that shared the storage
  `abr` took each other's vzdump runs for their own, and their incrementals
  missed changes. The node helper's `ensure-storage` and `remove-storage` add
  and remove such a storage, by that name only; the run files of a server
  with one carry its name (`backup-<vmid>-abr-<id>`,
  `restore-<vmid>-<ctime>-abr-<id>`), and the provider reads them by it. The
  storage `abr` keeps the names that servers of earlier versions write.
- The node helper's `collect-config cluster` and `collect-config node` stream
  a node's and its cluster's configuration for abr-core's inventory backups,
  as `formats/collect-config.md` fixes it, with the collection and report
  formats, their schemas and examples. The cluster part takes `config.db` and
  its WAL as plain files, only when two reads of the database are equal and
  the WAL did not start again meanwhile, never through SQLite, since pmxcfs
  holds no lock on it; then the files of `/etc/pve` and the corosync key and
  configuration. The node part takes an allowlist of files, each marked
  restore or reference, and a report of read-only commands with the local
  accounts. The helper writes nothing on the node, follows no link, logs no
  content, and keeps to limits of size and time. Tests in `t/collect.t`.
- The run and result file formats, version 1, with their JSON schemas and
  examples, in `formats/`. A restore chain may span the folders of several
  sessions, with entries such as `<session>/<name>`.
- `RunFile.pm`: reads the run file of a backup or restore and checks it
  against the schema's rules (owner and mode, format and version, expiry, the
  task's user and storage, and every value), returning untainted values, and
  replaces result files atomically.
- A restore from S3 passes the run file's `repository.s3.read_threads` and
  `read_ahead` to nbdkit-abr-plugin as `threads` and `read-ahead`: how many
  threads fetch and decode the chain's stored blocks, and how many blocks they
  fetch ahead. Without them the plugin reads S3 with its own defaults.
- `abr-disk-tools` as a submodule, for `abr-nbd-tool` and `nbdkit-abr-plugin`.
- The "abr" storage, `PVE::Storage::Custom::AbrPlugin`: a backup provider
  storage without properties of its own, whose restore points AltaStor keeps.
- The provider, `PVE::BackupProvider::Plugin::Abr`. A backup runs
  `abr-nbd-tool` for each disk, several at a time, with the keys on standard
  input and a share mounted read-write in a private mount namespace; a restore
  serves each disk's chain with nbdkit and `nbdkit-abr-plugin` on a kernel NBD
  device, with the keys on pipes and the share mounted read-only. Tasks without
  a run file, or started by another user than the run file names, are refused.
  A stopped task lets the running tools discard what they wrote before it ends.
  A disk whose writes to an SMB share were lost when its file was closed fails
  with the cause, instead of leaving a backup that does not restore. An nbdkit
  that has not ended 2 s after its disk is done, such as one whose read still
  waits for the repository, is killed. The tools and nbdkit get SIGTERM when the
  task's process dies, also when it is killed alone, so none goes on reading a
  VM's export or writing a backup nobody registers, and a tool ended by a signal
  says which instead of reporting exit code 0.
- The `abr-pve-backup` package: `make binaries` builds `abr-nbd-tool` and
  `nbdkit-abr-plugin` in release mode from the submodule, and `make deb` puts
  the package together with `dpkg-deb`: the Perl modules, the binaries in
  `/usr/lib/abr`, the `nbd` module loaded at boot with 64 devices instead of
  16, and the copyright with the notices and licences of what the binaries
  contain. Installing it loads the `nbd` module, again with the new device count
  when no device is in use, and reloads PVE's daemons.

### Changed

- `abr-nbd-tool` does not wait for the EC2 metadata service when the
  repository names a region or an endpoint.
- The provider no longer copies vzdump's task log to `/run/abr`, where
  nothing read it: abr-core reads the log through PVE's API as the task runs.
- `abr-nbd-tool` and `nbdkit-abr-plugin` load OpenSSL, curl and zlib from
  Debian instead of carrying static copies built by vcpkg, so that their
  security fixes reach the nodes with Debian's updates. The package depends on
  `libcurl4t64`, `libssl3t64` and `zlib1g` for them, which every Proxmox VE
  node has already.
- The package's `abr-nbd-tool` reads every backup under a folder in one run,
  with `info --recursive` and `meta_load --recursive`, and tells whether a key
  decrypts a backup, with `info --key`. The provider runs none of these, and
  its backups and restores work as before.
- The package's `abr-nbd-tool` takes `--group-write`, which opens a storage
  folder its group may write into, as abr-core uses for the root of an SMB
  repository that an admin shares by hand. The provider does not run it, and
  its backups and restores work as before.
- A full backup spends less CPU time on the empty parts of a disk that the
  server does not report as empty. The package takes abr-disk-tools 9e062e2,
  which looks for them 8 bytes at a time.

### Fixed

- A backup to an SMB or file repository whose `abr-nbd-tool` was killed
  outright, as by a node that crashes or loses power, left an empty index
  beside a part of the data, and a listing of the repository showed it as a
  backup that did not open. The package takes abr-disk-tools 4a848b8, which
  gives an index its name only when the backup is complete, and flushes the
  data and the index before it reports the backup as written.
- A restore from S3 could fail with "Failed to flush response stream" when the
  storage answered a small read with a temporary error, such as `503 SlowDown`
  under load, which was not tried again. The package takes abr-disk-tools
  b2262a4, which tries a read of any size again.
- The node helper's `cluster-info` named no node on a node that is not in
  a cluster, where `/etc/pve/.members` has no `nodelist`. abr-core's rescan
  then never read the certificate such a node serves its API with in place
  of the default one, `pveproxy-ssl.pem`, and refused the node's API.
  The helper now names that node alone, by `nodename`, with its SSH host
  keys and its certificate.
- A backup to S3 whose name was taken could delete the index of the backup
  stored there, when the server failed to answer the check of the name, for
  example under load. The package's `abr-nbd-tool` takes abr-disk-tools
  9bd1b50, which refuses the backup then and keeps the stored one.
- A backup to S3 no longer fails once one disk has stored about 49 to 78
  GiB, where its upload reached the 10,000 parts that S3 takes. The
  package's `abr-nbd-tool` takes abr-disk-tools cc47414, whose backup
  library sizes the parts from the disk; a disk over 47 TiB is refused
  before anything is written.
- `abr-nbd-tool` removes a backup index first, so a removal that stops
  halfway leaves no listed backup without its data, and refuses an
  encrypted backup when it gets no random data for its key.
- The prerm took only the storage named `abr` out of PVE's configuration
  with the last node; it now takes every storage of type abr, each backup
  server's own included, and names them while another node keeps them.
- The logs of the nbdkit servers of restores in `/var/log/abr`, one for
  every disk of every restore, were never removed. A `tmpfiles.d` rule now
  has systemd's daily clean-up remove those older than 30 days.
- The node helper kept a run's secrets for an hour at most, whatever the run
  file's expiry said, so a backup that waited longer for the node's vzdump
  lock lost them even with a longer `ALTASTOR_PVE_RUN_FILE_MINUTES` in
  abr-core. The offer now lasts as long as the run file, up to a day.
- When one disk of a VM fails, the backup's error no longer names the disks
  stopped because of it, or not started yet, as failed with its cause. It
  names only the disks that failed themselves. Each of the others is a warning
  in the task log, also one that never started, and its entry in the result
  file names the disk that failed in the new field `stopped_by`, from which
  abr-core warns of it. A disk whose tool had ended by itself when another one
  failed keeps its own cause and counts as failed, not as stopped.
- A backup whose vzdump task waits for the node's lock no longer fails with
  "the secrets of run ... are not on offer" when abr-core restarts in that
  wait. The node helper's `hand-secrets` withdrew the secrets as soon as it
  lost abr-core's connection, so the task found none once it got the lock. It
  now keeps them for as long as the run's task runs on the node, at most until
  the run file expires, and withdraws them when the task has ended, when no
  task starts within 15 seconds, or when the run file is removed. An offer
  that ends also leaves the socket of a newer one for the same run alone.
- The S3 access key of a repository is no longer on the command line of the
  node's `abr-nbd-tool`, in a backup or in the check of the repository, nor on
  that of nbdkit in a restore, where every local user could read it with `ps`
  and it went into process listings, monitoring snapshots and crash reports.
  The tool gets it on standard input as `access-key=`, beside the secret key,
  and nbdkit from a pipe as `access-key=-<fd>`, as it gets the secret key.
  The package's `abr-nbd-tool` and `nbdkit-abr-plugin` take the access key
  that way, and the provider and the helper's `check-repository` use it.
- A first setup of a cluster that fails no longer leaves the package on the
  nodes it was installed on. abr-node-helper's new `remove-package`, which
  abr-core asks for on those nodes, purges the package and the dependencies
  apt brought in for it alone: those its removal leaves unneeded, and not the
  ones that were unneeded before. apt waits at most a minute for
  dpkg's lock. The helper refuses while the cluster has a storage of type
  "abr", which every node needs the package for.
- `make deb` builds the package when `BUILD` is an absolute path. It failed
  with "dpkg-shlibdeps found no dependencies".
- Removing the package from a node no longer leaves the "abr" storage in
  `/etc/pve/storage.cfg` for good, with PVE warning "unsupported type 'abr'"
  on every `pvesm` and `pvesh` command of the node. The new prerm removes the
  storage when no other node of the cluster has the package, as PVE on each
  node lists no storage of type "abr" there; otherwise it names the nodes that
  keep it, and those that did not answer. An upgrade leaves the storage alone,
  and a failure never stops the removal.
- A backup or restore into a repository the node cannot reach no longer starts
  its task and fails only once vzdump has frozen the guest and made its
  fleecing images, or once the restore has stopped the VM it replaces or
  created a new one. abr-node-helper's new `check-repository` opens the
  repository on its standard input with the secrets given with it, before
  abr-core changes anything for the run: `abr-nbd-tool info` asks for the S3
  bucket, or opens the top folder of the SMB share mounted read-only in a
  private mount namespace. The answer gives the reason in the words the run
  itself would use, and the check gives up after 90 s.
- A share that does not mount is reported with mount's own error. The reason
  no longer ends in mount.cifs's pointer to its manual page, which it prints
  last after most errors. It separates the addresses mount.cifs could not
  connect to from "Unable to find suitable address.", which mount.cifs runs
  together on one line. A restore names the error instead of "no reason given".
- abr-node-helper locks its memory on arm64 too. It called `mlockall` by its
  amd64 number, which is `setfsuid` on arm64.
- A backup or restore that installs or upgrades the package on a node no longer
  fails with "storage 'abr' does not exist" when it starts within seconds of the
  install. pve-manager's trigger reloads PVE's daemons once dpkg is done, and
  pvedaemon and pveproxy stop their old workers only 5 s after the new ones
  start, so a vzdump or restore could reach an old worker without the storage.
  abr-node-helper's `install-package` now answers once no worker of pvedaemon
  or pveproxy is older than the installed storage plugin and no stopping worker
  of pvedaemon remains, for up to 60 s after the plugin was put in place.
  `package-status` waits the same way when another request has just installed
  the package. Workers that are still there when the time is over are named in
  the answer as `old_workers` and in the syslog.
- An install or removal of the package no longer leaves pveproxy, and with it
  the node's API and web console, or another of PVE's daemons stopped. A daemon
  that gets a second reload within moments of the first, as from logrotate next
  to pve-manager's trigger, ends, and systemd does not start it again.
  abr-node-helper's `install-package` and `remove-package` now start the daemons
  that ran before and ended, and name them in the answer as `started_services`,
  or as `stopped_services` when they do not start again.
- A backup stopped from abr-core no longer leaves its VM locked `backup` with
  its fleecing images, and the guest frozen when the stop came during the guest
  agent's freeze, so that every later backup failed with "VM is locked
  (backup)". PVE stops a task with SIGTERM and SIGKILL 5 s later, and vzdump
  takes the SIGTERM during the freeze for a failed freeze and goes on until the
  SIGKILL ends it before its clean-up. abr-node-helper's new `stop-run` command
  leaves a stop file that names the run, and the provider fails the backup at
  its next step: `backup_init`, the bitmap query, or `backup_vm`, where it stops
  the running tools; vzdump's own error path then thaws the guest, removes the
  snapshot access and the fleecing images, and unlocks the VM. The new
  `clean-backup` command repairs what a killed task leaves on its VM, in the
  order of vzdump's error path: it stops the NBD server and tears down the
  snapshot access in QEMU, detaches and frees the fleecing images, thaws the
  guest once its agent answers, stops a VM vzdump started for the backup, and
  removes the lock last. It acts only on a VM that still has the lock `backup`
  and on which no task works, and keeps the lock while QEMU holds the snapshot
  access or an image; what stays is reported with the command that clears it.
  Before, the VM had to be unlocked and restarted by hand.
- A restore whose task is killed outright no longer leaves its kernel NBD
  device attached and its VM locked `create` for good. The provider records
  each device it attaches in `/run/abr/nbd`, and abr-node-helper's new
  `clean-restore` command detaches the devices of a run whose task is gone,
  stops its nbdkit, and unlocks the VM, which abr-core then removes.
- A restore stopped from abr-core no longer leaves a kernel NBD device that
  hangs LVM on the node. PVE stops a task with SIGTERM to its process group and
  SIGKILL 5 s later. nbdkit now has a process group of its own, so the stop no
  longer ends it while the kernel still sends it reads, which the device would
  keep pending until it is detached, and every LVM command on the node waited
  for. The provider detaches the device first and then stops nbdkit, which gets
  2 s instead of 10 s, so that qemu-server can still remove the new volumes
  before the SIGKILL. An attach that fails or is interrupted after `nbd-client`
  attached the device detaches it again, and the device's record names the
  `nbd-client` process before a stop can interrupt the attach; before, the
  record was removed and the device stayed attached. `spawn` holds the stop
  signals while it forks, so that a handler that dies runs in the task alone,
  once the caller knows the child.
- Installing the package rewrites LVM's `global_filter` from PVE's earlier
  default to the current one, which rejects `/dev/nbd*` as well, so that a
  device left by a killed restore cannot make LVM commands on the node wait.
  pve-manager sets that filter on new installations only. Any other filter
  stays as it is, with a warning.
- A backup whose vzdump task was killed after it allocated its fleecing
  images and before it recorded them in the VM's config no longer makes every
  later backup of the VM fail with `lvcreate ... vm-<vmid>-fleece-0 ... already
  exists`. qemu-server frees only the images it recorded, and removing the VM
  keeps the others too. The run file's new `options.fleecing_storage` names the
  storage abr-core gives vzdump for them, and before vzdump allocates the
  images of a backup, while the VM is locked for it, the provider frees the
  VM's images there that the VM's config neither records nor uses, and logs
  each one. An image that stays is a warning in the task log and the result.
- On Proxmox VE 9.3 every `pvesm`, `pvesh` and `qm` command on a node no
  longer warns that `AbrPlugin` implements an older storage API. The storage
  declares API version 17, whose changes it was checked against: it names no
  guest volumes and declares no properties, and the provider returns the guest
  configuration of a restore as the backup got it, with its identity.

### Security

- The key of an encrypted backup goes through Argon2id, with a salt of each
  backup's own, before it protects the backup's data key. A key is so slow to
  guess for whoever has a copy of a repository.
