# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
# Restores: in place over a damaged VM, stopped midway, while retention runs on the chain, several at once, and of a
# VM with more disks than the 16 NBD devices a node used to have.

import time

from cases import case
from lab import CheckFailed, LabError, session_failure, session_text
from steps import backup, notes_of, point_of, restore_new, vm_with_job
from testvm import DISK_ID, FILES, check_restored, restored_vmid


def wait_for_text(lab, session_id, text, timeout=900):
    """Waits until a running session's log says something; fails when the session ends first."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        session = lab.abr.session(session_id)
        if text in session_text(session):
            return session
        if session.get("state") in ("completed", "failed", "stopped", "canceled"):
            raise CheckFailed(f"session ended {session.get('state')} before its log said '{text}'")
        time.sleep(2)
    raise CheckFailed(f"session {session_id} did not say '{text}' within {timeout} s")


def expect_clean(lab, node, label):
    left = node.leftovers()
    if left:
        raise CheckFailed(f"{label}: node {node.name} keeps {left}")
    lab.log(f"  {label}: nothing left on {node.name}")


@case("restore-in-place", "a damaged running VM restored in place, keeping its VMID, and started", "restore")
def restore_in_place(lab):
    with vm_with_job(lab, "inplace", "lvmthin") as vm:
        vm.write("a", data_mib=64)
        vm.remember("1")
        first = backup(lab, vm, "full", "Full")
        vm.write("b", data_mib=32)
        second = backup(lab, vm, "incremental", "Incremental")
        vm.guest(f"dd if=/dev/zero of={DISK_ID}scsi1 bs=1M count=256 oflag=direct status=none; rm -rf {FILES}; sync")
        mac = vm.config().get("net0")
        restored = lab.abr.restore(point_of(first), "--in-place", "--force", "--power-on")
        if restored_vmid(lab, restored, vm.name) != vm.vmid:
            raise CheckFailed("the in-place restore did not keep the VMID")
        if vm.config().get("net0") != mac:
            raise CheckFailed(f"the in-place restore changed the adapter: {mac} -> {vm.config().get('net0')}")
        check_restored(lab, vm.vmid, vm.expected["1"], "in place, from the full", keep=True)
        return notes_of(first, second, restored)


def stop_restore(lab, tag, storage_key, same_node):
    """Stops a restore while PVE copies the data disk: the session must end stopped, the VM it made must be gone and
    the target node must keep no NBD device, nbdkit or run file."""
    with vm_with_job(lab, tag, "lvmthin", data_gib=4) as vm:
        vm.write("a", data_mib=1536, seek_mib=0)
        first = backup(lab, vm, "full", "Full")
        name = f"{vm.name}-r1"
        node = vm.node if same_node else lab.other_node(vm.node.name)
        session_id = lab.abr.restore(point_of(first), "--new-name", name, "--target-inventory", lab.abr.inventory,
                                     "--target-host", node.name, "--datastore", lab.storages[storage_key]["name"],
                                     wait=False)
        wait_for_text(lab, session_id, "drive-scsi1: PVE copies it")
        time.sleep(5)
        lab.abr.run("session", "stop", "--id", session_id)
        stopped = lab.abr.wait(session_id)
        if stopped.get("state") != "stopped":
            raise CheckFailed(f"the stopped restore ended {stopped.get('state')}")
        if lab.vm_by_name(name):
            raise CheckFailed(f"the stopped restore left VM {name}")
        expect_clean(lab, node, "stopped restore")
        return notes_of(first, stopped)


@case("restore-stop", "a restore to ZFS on another node stopped midway: the VM it made is removed, no NBD device "
      "stays", "restore")
def restore_stop(lab):
    return stop_restore(lab, "rstop", "zfs", same_node=False)


# PVE's stop sends SIGTERM to the task's process group and SIGKILL 5 s later; on LVM-thin the removal of the new
# volumes runs within that time, and LVM scans the NBD devices the restore read from.
@case("restore-stop-lvmthin", "a restore to LVM-thin on the VM's own node stopped midway: the VM it made is removed, "
      "no NBD device stays", "restore")
def restore_stop_lvmthin(lab):
    return stop_restore(lab, "rstoplv", "lvmthin", same_node=True)


@case("restore-retention", "the oldest point restored while retention removes the chain's expired segments",
      "restore", "control")
def restore_retention(lab):
    with vm_with_job(lab, "rret", "lvmthin") as vm:
        storage = lab.storages["lvmthin"]["name"]
        sessions = []
        for segment in range(3):
            vm.write(f"f{segment}", data_mib=64)
            vm.remember(f"full{segment}")
            sessions.append(backup(lab, vm, f"full {segment + 1}", "Full", full=segment > 0))
            vm.write(f"i{segment}", data_mib=16)
            vm.remember(f"inc{segment}")
            sessions.append(backup(lab, vm, f"incremental {segment + 1}", "Incremental"))
        # The first two segments become older than the job's retention, so that retention removes them.
        lab.age_points([point_of(s) for s in sessions[:4]], days=3)
        # The backup server holds the catalog in memory: it reads the older dates when it starts.
        lab.server("stop")
        lab.server("start")
        lab.abr.run("job", "edit", "--name", vm.job, "--retention-days", 1, "--retention-min-fulls", 1)
        preview = lab.abr.run("job", "retention", "--name", vm.job, "--dry-run")
        if preview.get("clock_blocked"):
            raise LabError(f"retention is blocked by the server clock guard; check the time and run "
                           f"`abr system clock confirm`: {str(preview.get('clock_blocked'))[:200]}")
        would = (preview.get("summary") or {}).get("removed")
        lab.log(f"  retention would remove {would} restore point(s)")
        if not would:
            raise LabError(f"retention would remove nothing from the aged chain: {str(preview)[:300]}")
        name = f"{vm.name}-r1"
        session_id = lab.abr.restore(point_of(sessions[1]), "--new-name", name, "--target-inventory",
                                     lab.abr.inventory, "--target-host", vm.node.name, "--datastore", storage,
                                     wait=False)
        wait_for_text(lab, session_id, "drive-scsi0: PVE copies it")
        retention = lab.abr.run("job", "retention", "--name", vm.job, check=False)
        summary = retention.get("summary") or {}
        reasons = [c.get("skipped_reason") for c in retention.get("chains") or [] if c.get("skipped_reason")]
        lab.log(f"  retention during the restore: removed {summary.get('removed')}, skipped {reasons}")
        restored = lab.abr.wait(session_id)
        if restored.get("state") != "completed":
            raise CheckFailed(f"the restore ended {restored.get('state')} after retention removed "
                              f"{summary.get('removed')} point(s) of its chain: {session_failure(restored)[:300]}")
        check_restored(lab, restored_vmid(lab, restored, name), vm.expected["inc0"], "oldest incremental")
        if summary.get("removed"):
            raise CheckFailed(f"retention removed {summary.get('removed')} point(s) of a chain a restore was "
                              "reading, though the restore survived it")
        after = lab.abr.run("job", "retention", "--name", vm.job)
        lab.log(f"  retention after the restore: removed {(after.get('summary') or {}).get('removed')}")
        return notes_of(*sessions, restored) + [{"retention_during": summary, "skipped": reasons}]


@case("restore-concurrent", "one point restored three times at once, twice to one node and once to the other",
      "restore")
def restore_concurrent(lab):
    with vm_with_job(lab, "rconc", "rbd") as vm:
        vm.write("a", data_mib=256)
        vm.remember("1")
        first = backup(lab, vm, "full", "Full")
        storage = lab.storages["rbd"]["name"]
        here, there = vm.node.name, lab.other_node(vm.node.name).name
        targets = [(here, f"{vm.name}-r1"), (here, f"{vm.name}-r2"), (there, f"{vm.name}-r3")]
        started = []
        for node, name in targets:
            started.append((name, lab.abr.restore(point_of(first), "--new-name", name, "--target-inventory",
                                                  lab.abr.inventory, "--target-host", node, "--datastore", storage,
                                                  wait=False)))
        results = []
        for name, session_id in started:
            session = lab.abr.wait(session_id)
            if session.get("state") != "completed":
                raise CheckFailed(f"concurrent restore {name} ended {session.get('state')}: {session.get('message')}")
            results.append((name, session))
        for name, session in results:
            check_restored(lab, restored_vmid(lab, session, name), vm.expected["1"], f"concurrent restore {name}",
                           network=False)
        return notes_of(first, *[s for _, s in results])


@case("restore-many-disks", "a VM with 17 data disks, more than the 16 NBD devices a node used to have", "restore")
def restore_many_disks(lab):
    storage = lab.storages["lvmthin"]["name"]
    extra = " ".join(f"--scsi{n} {storage}:1,discard=on" for n in range(2, 18))
    with vm_with_job(lab, "disks", "lvmthin", extra=extra) as vm:
        for n in range(1, 18):
            vm.write(f"d{n}", data_mib=8, files=0, drive=f"scsi{n}")
        vm.remember("1")
        if len(vm.expected["1"]["disks"]) != 17:
            raise CheckFailed(f"the guest shows {len(vm.expected['1']['disks'])} data disks, expected 17")
        first = backup(lab, vm, "full of 18 disks", "Full")
        restore_new(lab, vm, first, vm.expected["1"], "VM with 18 disks", lab.other_node(vm.node.name).name,
                    lab.storages["zfs"]["name"])
        return notes_of(first)


@case("restore-passthrough", "a disk passed through by its path: kept as it is in place, a volume in a new VM",
      "restore")
def restore_passthrough(lab):
    storage = lab.storages["lvmthin"]
    with vm_with_job(lab, "rpass", "lvmthin") as vm:
        node = vm.node
        vg = node.sh(f"pvesh get /storage/{storage['name']} --output-format json | "
                     f"python3 -c 'import json,sys; d=json.load(sys.stdin); print(d[\"vgname\"], d[\"thinpool\"])'")
        vgname, pool = vg.split()
        lv = f"abr-m5-pt-{vm.vmid}"
        node.sh(f"lvcreate -q -V 1G -T {vgname}/{pool} -n {lv}")
        try:
            node.sh(f"qm set {vm.vmid} --scsi2 /dev/{vgname}/{lv},backup=1")
            vm.guest("udevadm settle; for i in $(seq 1 30); do "
                     "test -b /dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi2 && exit 0; sleep 1; done; exit 1")
            vm.write("a", data_mib=32)
            vm.write("p", data_mib=32, files=0, drive="scsi2")
            vm.remember("1")
            first = backup(lab, vm, "full with a passthrough disk", "Full", disks={"scsi2": "full"})
            vm.write("q", data_mib=32, files=0, drive="scsi2", seek_mib=200)
            vm.write("b", data_mib=16)
            after = vm.state()
            restored = lab.abr.restore(point_of(first), "--in-place", "--force", "--power-on")
            if "/dev/" + vgname not in str(vm.config().get("scsi2")):
                raise CheckFailed(f"the in-place restore replaced the passthrough disk: {vm.config().get('scsi2')}")
            expected = {"disks": dict(vm.expected["1"]["disks"], scsi2=after["disks"]["scsi2"]),
                        "files": vm.expected["1"]["files"]}
            check_restored(lab, vm.vmid, expected, "in place, passthrough disk kept", keep=True, network=False)
            new, vmid = restore_new(lab, vm, first, vm.expected["1"], "new VM, passthrough disk as a volume",
                                    node.name, storage["name"], network=False, check=False)
            warned = [str(w.get("message", "")) for w in new.get("warnings") or [] if isinstance(w, dict)]
            if not any("was a physical disk" in w for w in warned):
                raise CheckFailed(f"the restore to a new VM did not warn about the passthrough disk: {warned}")
            check_restored(lab, vmid, vm.expected["1"], "new VM, passthrough disk as a volume", network=False)
            return notes_of(first, restored, new)
        finally:
            node.run(f"qm stop {vm.vmid}; qm set {vm.vmid} --delete scsi2", check=False)
            node.run(f"lvremove -q -y {vgname}/{lv}", check=False)
