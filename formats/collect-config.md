# ABR for Proxmox VE: collect-config, version 1

`collect-config` is the node helper's way to hand abr-core the configuration of a node and of its cluster, for an
inventory backup. abr-core builds the backup from it, encrypts it and stores it in the repositories; the helper only
reads. This file fixes what the helper prints, so that the Perl side and abr-core's side can be built apart.

- `collection.schema.json`: the manifest that ends the stream, JSON Schema 2020-12.
- `report.schema.json`: `nodes/<name>/report.json` in the stream, the same.
- `validate.py FILE...` checks both by their `format` field.

The plan is the Confluence page "ABR backup of Proxmox VE configuration: implementation plan" (decisions D6, D7, D22,
D23 and the work item C1). Where this file and the page differ, tell the author of the page.

## The commands

```
perl -T /etc/pve/priv/abr-node-helper collect-config cluster
perl -T /etc/pve/priv/abr-node-helper collect-config node
```

No arguments and nothing on standard input. Standard output is a tar stream and nothing else; standard error holds
short messages for the log of the task (never the content of a file). The request is granted only through the key's
forced command, as every helper command is, and is logged to syslog like the others.

| Exit code | Meaning |
| --- | --- |
| 0 | The stream is whole: it ends with `manifest.json`. A part the helper cut short is still exit 0, with `complete: false` and the reason in `warnings` |
| 1 | The helper failed. Whatever was sent is to be thrown away |
| 2 | The helper refused (as for any command; an older helper answers `unknown command`, and abr-core updates it) |

abr-core accepts a stream only when exit code is 0, the last member is `manifest.json`, and every file's SHA-256 in the
manifest equals the content that arrived.

The helper never writes: no temporary file, no file on the node, no change to a service. It never opens
`config.db` through SQLite, sqlite3 or DBD::SQLite (D22). It does not need sqlite3.

## The stream

A tar with members for regular files and symbolic links only. POSIX ustar (with the prefix field) or pax; abr-core
reads both with Python's tarfile. A name is relative, with no leading `/`, no `..` and no empty part, and at most 255
bytes: a longer one is skipped and listed in `skipped` as `name-too-long`. Members are root:root, mode 0600 in the
tar itself; the file's real mode, owner and times go in the manifest (`mode`, `uid`, `gid`, `mtime`), because pmxcfs
shows every file as root:www-data and a restore sets modes from the manifest. Symbolic links are members of type link
and are never followed. Nothing else is taken: no devices, sockets, FIFOs or directories (directories are made from
the file names).

### collect-config cluster

| Member | Content |
| --- | --- |
| `cluster/raw/config.db` | `/var/lib/pve-cluster/config.db`, read as a file |
| `cluster/raw/config.db-wal` | `/var/lib/pve-cluster/config.db-wal`, read as a file; absent when there is none |
| `cluster/pve/<path>` | the files of `/etc/pve` as the mount shows them, `priv/` included; the links are recorded (`local`, `qemu-server`, `lxc`, `openvz`) |
| `cluster/corosync/authkey` | `/etc/corosync/authkey` |
| `cluster/corosync/corosync.conf` | `/etc/corosync/corosync.conf` |
| `manifest.json` | the last member |

The database. Reading `config.db` and `config.db-wal` as plain files, in this order: `config.db`, `config.db-wal`,
`config.db` again, then the first 32 bytes of `config.db-wal` again. When the two reads of `config.db` differ, or the
log's header is no longer the one of the copy, start again, ten times at most. Equal reads of `config.db` alone are not
enough: a log that starts again while it is read gives its old beginning without the later frames. Otherwise send
`cluster/raw/config.db` and `cluster/raw/config.db-wal`, and put `database: {"state": "stable", "reads": N, ...}` in the
manifest. When ten tries give no two equal reads, send no `raw` member and put `"state": "unstable"` in the manifest and
a warning; the file tree still goes. A node with no `config.db` has `"state": "missing"`. abr-core makes the single
file from the two (checkpoint, integrity check); the helper does not try. C0 showed that this method gave no failure in
450 copies at up to about 7000 writes a second, and that any SQLite client on the live file breaks pmxcfs.

The files of `/etc/pve`. Take the regular files and links under it. Skip the names that begin with a dot at the top
(`.version`, `.members`, `.vmlist`, `.clusterlog`, `.rrd`, `.debug`): they are pmxcfs's, not configuration. A file that
cannot be read, or that vanishes while it is read, goes in `skipped` with its reason, and the part still goes on.
`quorate` is the answer of `pvecm status` (`Quorate: Yes`); `null` when it cannot be told, and for a node in no
cluster (no `/etc/pve/corosync.conf`).

### collect-config node

| Member | Content |
| --- | --- |
| `nodes/<name>/files/<path>` | an allowlisted file, `<path>` being its absolute path without the leading `/` (`nodes/pve1/files/etc/hosts`) |
| `nodes/<name>/report.json` | the report, see below |
| `manifest.json` | the last member |

`<name>` is the node's name, the first label of `/etc/hostname`, the same as `node` in the manifest. Each allowlisted
file carries `how`: `restore` or `reference` (D23).

The allowlist is in the helper, never in the request: `@NODE_FILES` in `src/abr-node-helper`, the list the rehearsals
settled, below. Tell abr-core's side before adding a path. A directory in the list means every regular file under it,
links recorded, links to directories not followed. A path that is not there is left out without a word.

```
restore    /etc/hostname /etc/hosts /etc/resolv.conf
reference  /etc/network/interfaces /etc/network/interfaces.d /usr/local/lib/systemd/network /etc/systemd/network
restore    /etc/ssh/ssh_config /etc/ssh/ssh_config.d /etc/ssh/sshd_config /etc/ssh/sshd_config.d /etc/ssh/ssh_host_*
restore    /root/.ssh /root/.bashrc /root/.profile /root/.forward
reference  /etc/fstab /etc/kernel/cmdline /etc/kernel/proxmox-boot-uuids
restore    /etc/hostid /etc/zfs /etc/ceph          (but /etc/zfs/zpool.cache is reference)
restore    /etc/iscsi /var/lib/iscsi /etc/multipath.conf /etc/multipath /etc/mdadm /etc/crypttab
restore    /etc/lvm/lvm.conf /etc/lvm/lvmlocal.conf /etc/lvm/profile
reference  /etc/lvm/backup                         (not /etc/lvm/archive: 54 MB on a lab node)
restore    /etc/modules /etc/modules-load.d /etc/modprobe.d /etc/sysctl.conf /etc/sysctl.d /etc/udev/rules.d /etc/default
restore    /etc/apt /etc/vzdump.conf /etc/chrony /etc/ntp.conf /etc/timezone
restore    /etc/aliases /etc/mailname /etc/postfix/main.cf /etc/postfix/sasl_passwd
restore    /etc/cron.d /etc/crontab /var/spool/cron/crontabs /etc/systemd/system /etc/sudoers.d /usr/local/bin /usr/local/sbin
restore    /etc/iptables /etc/nftables.conf
restore    /etc/corosync/qdevice                   (the QDevice's own files; /etc/corosync differs per node)
```

Account files (`/etc/passwd`, `/etc/shadow`, `/etc/group`) are not taken; the report lists the local accounts (D23).
Nor are apt's credentials, `/etc/apt/auth.conf` and `/etc/apt/auth.conf.d`, which hold the subscription key: a new
installation gets its own.

### The report

`nodes/<name>/report.json`, format `abr-pve-report`. Each command runs with no shell, a fixed `PATH`, a time limit of 20
seconds, standard output cut at 1 MiB (`truncated: true`), standard error kept only when the status is not 0. A program
that is not installed has `status: null` and `error: "not-installed"`; one killed at its time limit has `error:
"timeout"`. The commands, in this order:

```
pveversion -v        hostnamectl          ip -j addr           ip -j link           ip -j route
lsblk -J -O          lsblk -f             pvs                  vgs                  lvs
zpool status         zpool list           pvesm status         apt-mark showmanual  apt-cache policy
lscpu                lsmod                smartctl --scan      mount                df -h
sysctl -a            proxmox-boot-tool status                  pvecm status         lspci -nn
cat /proc/cmdline    findmnt -J           timedatectl
```

The report also holds `accounts`: the local accounts from `/etc/passwd` as name, id, group id, home and shell, with
nothing else of the line. abr-core's guide takes the lists of disks, pools, volume groups, addresses and interface names
out of the commands' output, so a command's text is kept as it was printed and not reformatted.

## Limits

The limits are in the manifest's `limits`, so that abr-core sees the ones the helper used.

| Limit | Cluster part | Node part |
| --- | --- | --- |
| a file, whole | 8 MiB (pmxcfs's own files are far smaller) | 1 MiB |
| the files of the part, together | 320 MiB (pmxcfs holds at most 128 MiB and the part carries it twice) | 64 MiB |
| time | 120 s | 120 s |

A file over the limit is not cut: it is skipped and listed (`too-large`). The database files of the cluster part are not
held to the file limit, only to the part's. When the total or the time runs out, the helper stops adding files, lists
the file it stopped at (`limit`), still writes the manifest, sets `complete: false` and says so in `warnings`. abr-core
marks the backup partial. The report's commands share the part's time: each gets 20 seconds or what is left, and once
nothing is left the rest are `timeout` without running. The node part takes its files first and runs the commands
after them.

## Tests

`t/collect.t` runs the command under the scratch root `ABR_NODE_HELPER_ROOT`, as the helper's other tests run: a
stand-in `/etc/pve` and node, a database that changes between reads (its WAL is a FIFO, so that the test changes the
database exactly while the helper waits on the WAL), a node in no cluster, a file over the limit, links, a name longer
than 255 bytes, a command that hangs, a part over its size limit, and a check that nothing under the root was written.
It reads the stream back and checks every member against the manifest's sizes and checksums. Under the scratch root
`ABR_COLLECT_LIMITS=FILE,PART,SECONDS` sets lower limits. `validate.py` checks a manifest or report against its schema.
