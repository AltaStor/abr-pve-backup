# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
# Control of runs and what goes wrong around them: a stop from the backup server, the backup server restarted during a
# run, a lost result file, a package upgrade, a tool or the provider killed, a revoked API token, an HA migration,
# a guest without its agent, and a node that cannot reach the repository.

import functools
import glob
import json
import os
import re
import subprocess
import time
import urllib.parse

from cases import case
from cases_restore import expect_clean, wait_for_text
from lab import CheckFailed, LabError, session_failure, session_text
from steps import backup, disk_kinds, notes_of, point_of, restore_new, vm_with_job
from testvm import check_restored, restored_vmid

SLOW = ("--bandwidth-limit", 20)


def task_pid(upid):
    """The process of a PVE task, from its UPID."""
    return int(upid.split(":")[2], 16)


def running_upid(lab, session_id, kind="vzdump"):
    session = wait_for_text(lab, session_id, f"Started {kind} task" if kind == "vzdump" else "Started restore task")
    match = re.search(r"(UPID:[^ ]+:)", session_text(session))
    if not match:
        raise LabError(f"session {session_id} names no task")
    return match.group(1)


def wait_task_end(node, upid, timeout=1800):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        status = node.pvesh("get", f"/nodes/{node.name}/tasks/{upid}/status")
        if status.get("status") != "running":
            return status
        time.sleep(3)
    raise LabError(f"task {upid} still runs after {timeout} s")


def big_vm(lab, tag, storage="lvmthin", repository="s3", job_args=SLOW):
    """A VM with 768 MiB of new data on its data disk, and a job that reads at 20 MiB/s: a run of about 40 s."""
    return vm_with_job(lab, tag, storage, repository_key=repository, data_gib=2, job_args=job_args)


@case("control-stop", "a backup stopped from the backup server, then a complete backup", "control")
def control_stop(lab):
    with big_vm(lab, "cstop") as vm:
        vm.write("a", data_mib=768, seek_mib=0)
        vm.remember("1")
        session_id = lab.abr.start_job(vm.job)
        wait_for_text(lab, session_id, "drive-scsi1: full backup")
        time.sleep(8)
        lab.abr.run("session", "stop", "--id", session_id)
        stopped = lab.abr.wait(session_id)
        if stopped.get("state") != "stopped":
            raise CheckFailed(f"the stopped backup ended {stopped.get('state')}")
        expect_clean(lab, vm.node, "stopped backup")
        if vm.config().get("lock"):
            raise CheckFailed(f"the stopped backup left the VM locked: {vm.config().get('lock')}")
        lab.abr.run("job", "edit", "--name", vm.job, "--bandwidth-limit", 0)
        again = backup(lab, vm, "backup after the stop", "Full")
        restore_new(lab, vm, again, vm.expected["1"], "backup after the stop", vm.node.name,
                    lab.storages["lvmthin"]["name"], network=False)
        return notes_of(stopped, again)


def task_log_text(node, upid):
    return "\n".join(str(line.get("t", "")) for line in
                     node.pvesh("get", f"/nodes/{node.name}/tasks/{upid}/log", limit=5000) or [])


def wait_task_text(node, upid, text, timeout=300):
    """Waits until a task's log says something; fails when the task ends first."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if text in task_log_text(node, upid):
            return
        status = node.pvesh("get", f"/nodes/{node.name}/tasks/{upid}/status")
        if status.get("status") != "running":
            raise CheckFailed(f"task {upid} ended {status.get('exitstatus')} before its log said '{text}'")
        time.sleep(0.5)
    raise CheckFailed(f"task {upid} did not say '{text}' within {timeout} s")


def slow_freeze(vm, seconds):
    """A freeze hook in the guest that takes this long, as an application's pre-freeze script can."""
    vm.guest(f"mkdir -p /etc/qemu; printf '#!/bin/sh\\n[ \"$1\" = freeze ] && sleep {seconds}\\nexit 0\\n' > "
             "/etc/qemu/m5-hook; chmod 755 /etc/qemu/m5-hook; printf '[general]\\nfsfreeze-hook=/etc/qemu/m5-hook\\n' "
             "> /etc/qemu/qemu-ga.conf; nohup sh -c 'sleep 2; systemctl restart qemu-guest-agent' >/dev/null 2>&1 &")
    time.sleep(8)
    vm.wait_agent()


QEMU_STATE = ("perl -MJSON -MPVE::QemuServer::Monitor=mon_cmd -e '$v = shift; print to_json({ "
              "nodes => [sort map { $_->{\"node-name\"} } @{ mon_cmd($v, \"query-named-block-nodes\") }], "
              "exports => [sort map { $_->{id} } @{ mon_cmd($v, \"query-block-exports\") }] })' ")


def qemu_state(vm):
    """The block nodes and exports of the VM's QEMU."""
    return json.loads(vm.node.sh(QEMU_STATE + str(vm.vmid), quiet=True))


def backup_leftovers(vm, before, storage):
    """What a backup must not leave on its VM: a lock, fleecing images on the storage, frozen file systems, and block
    nodes or exports in QEMU that it did not have before the backup."""
    left = []
    if vm.config().get("lock"):
        left.append(f"lock {vm.config().get('lock')}")
    left += [f"fleecing image {volid}" for volid in fleecing_images(vm.node, storage, vm.vmid)]
    code, out, err = vm.node.run(f"qm guest cmd {vm.vmid} fsfreeze-status", check=False, quiet=True, timeout=120)
    if code != 0 or "thawed" not in out:
        left.append(f"guest file systems {(out or err).strip()[:120]}")
    now = qemu_state(vm)
    left += [f"QEMU block node {name}" for name in sorted(set(now["nodes"]) - set(before["nodes"]))]
    left += [f"QEMU block export {name}" for name in sorted(set(now["exports"]) - set(before["exports"]))]
    return left


def stop_backup(lab, vm, label, when):
    """Starts the VM's job, stops the session once when(node, upid) returns, and checks that the backup left nothing;
    returns the stopped session and how long the stop took."""
    before = qemu_state(vm)
    session_id = lab.abr.start_job(vm.job)
    upid = running_upid(lab, session_id)
    when(vm.node, upid)
    lab.abr.run("session", "stop", "--id", session_id)
    asked = time.monotonic()
    stopped = lab.abr.wait(session_id)
    took = time.monotonic() - asked
    status = wait_task_end(vm.node, upid, timeout=600)
    lab.log(f"  {label}: session {stopped.get('state')} after {took:.0f} s, task {status.get('exitstatus')}")
    if stopped.get("state") != "stopped":
        raise CheckFailed(f"{label}: the session ended {stopped.get('state')}: {session_failure(stopped)[:300]}")
    left = backup_leftovers(vm, before, lab.storages["lvmthin"]["name"])
    if left:
        raise CheckFailed(f"{label}: the stopped backup left {', '.join(left)}; the task log says: "
                          + " | ".join(task_log_text(vm.node, upid).splitlines()[-12:]))
    expect_clean(lab, vm.node, label)
    return stopped, took


@case("control-stop-freeze", "a backup stopped while the guest agent freezes the guest: the guest is thawed, and no "
      "lock, fleecing image or snapshot access stays; the next backup completes", "control")
def control_stop_freeze(lab):
    with vm_with_job(lab, "csfreeze", "lvmthin") as vm:
        vm.write("a", data_mib=64)
        vm.remember("1")
        slow_freeze(vm, 30)
        stopped, took = stop_backup(lab, vm, "stop during the freeze",
                                    lambda node, upid: wait_task_text(node, upid, "issuing guest-agent 'fs-freeze'"))
        again = backup(lab, vm, "backup after the stop", "Full")
        restore_new(lab, vm, again, vm.expected["1"], "backup after the stop", vm.node.name,
                    lab.storages["lvmthin"]["name"], network=False)
        return notes_of(stopped, again) + [{"stop_seconds": round(took)}]


@case("control-stop-start", "a backup stopped in the first seconds of its task leaves nothing; the next backup "
      "completes", "control")
def control_stop_start(lab):
    with vm_with_job(lab, "csstart", "lvmthin") as vm:
        vm.write("a", data_mib=64)
        stopped, took = stop_backup(lab, vm, "stop at the start", lambda node, upid: None)
        again = backup(lab, vm, "backup after the stop", "Full")
        return notes_of(stopped, again) + [{"stop_seconds": round(took)}]


@case("control-server-restart", "the backup server restarted during a backup, which it then registers", "control")
def control_server_restart(lab):
    with big_vm(lab, "crestart") as vm:
        vm.write("a", data_mib=768, seek_mib=0)
        vm.remember("1")
        session_id = lab.abr.start_job(vm.job)
        wait_for_text(lab, session_id, "drive-scsi1: full backup")
        lab.server("stop")
        time.sleep(15)
        lab.server("start")
        session = lab.abr.wait(session_id)
        if session.get("state") != "completed":
            raise CheckFailed(f"the backup the server lost ended {session.get('state')}: {session_failure(session)}")
        restore_new(lab, vm, session, vm.expected["1"], "backup across a server restart", vm.node.name,
                    lab.storages["lvmthin"]["name"], network=False)
        vm.write("b", data_mib=32)
        vm.remember("2")
        lab.abr.run("job", "edit", "--name", vm.job, "--bandwidth-limit", 0)
        second = backup(lab, vm, "incremental after it", "Incremental")
        restore_new(lab, vm, second, vm.expected["2"], "incremental after it", vm.node.name,
                    lab.storages["lvmthin"]["name"], network=False)
        return notes_of(session, second)


@case("control-server-restart-restore", "the backup server down while PVE completes a restore, then back",
      "control", "restore")
def control_server_restart_restore(lab):
    with vm_with_job(lab, "crrest", "lvmthin", data_gib=2) as vm:
        vm.write("a", data_mib=768, seek_mib=0)
        vm.remember("1")
        first = backup(lab, vm, "full", "Full")
        name = f"{vm.name}-r1"
        session_id = lab.abr.restore(point_of(first), "--new-name", name, "--target-inventory", lab.abr.inventory,
                                     "--target-host", vm.node.name, "--datastore", lab.storages["lvmthin"]["name"],
                                     wait=False)
        upid = running_upid(lab, session_id, kind="qmrestore")
        lab.server("stop")
        status = wait_task_end(vm.node, upid)
        lab.log(f"  PVE ended the restore task while the server was down: {status.get('exitstatus')}")
        lab.server("start")
        session = lab.abr.wait(session_id)
        if session.get("state") != "completed":
            raise CheckFailed(f"the restore PVE completed ended {session.get('state')}: {session_failure(session)}")
        check_restored(lab, restored_vmid(lab, session, name), vm.expected["1"], "restore across a server restart")
        return notes_of(first, session)


@case("control-lost-result", "a backup whose result file is lost: its session fails, the next backup is complete",
      "control")
def control_lost_result(lab):
    with big_vm(lab, "clost") as vm:
        vm.write("a", data_mib=256, seek_mib=0)
        first = backup(lab, vm, "full", "Full")
        vm.write("b", data_mib=512, seek_mib=1024)
        vm.remember("2")
        session_id = lab.abr.start_job(vm.job)
        upid = running_upid(lab, session_id)
        lab.server("stop")
        wait_task_end(vm.node, upid)
        vm.node.sh(f"rm -f /run/abr/backup-{vm.vmid}.result.json")
        lab.server("start")
        lost = lab.abr.wait(session_id)
        lab.log(f"  backup with the lost result: {lost.get('state')}: {session_failure(lost)[:200]}")
        if lost.get("state") == "completed":
            raise CheckFailed("a backup whose result file was lost completed")
        vm.write("c", data_mib=16, seek_mib=1900)
        vm.remember("3")
        lab.abr.run("job", "edit", "--name", vm.job, "--bandwidth-limit", 0)
        after = lab.abr.run_job(vm.job)
        lab.log(f"  next backup: {after.get('resolved_backup_type')} ({after.get('resolved_backup_reason')})")
        # The lost run moved PVE's bitmaps on, so an incremental now would miss what was written before it.
        if "Full" not in str(after.get("resolved_backup_type")):
            raise CheckFailed(f"the backup after the lost result was {after.get('resolved_backup_type')}, expected a "
                              "full")
        restore_new(lab, vm, after, vm.expected["3"], "backup after the lost result", vm.node.name,
                    lab.storages["lvmthin"]["name"], network=False)
        return notes_of(first, lost, after)


def package_version(path):
    """The version in a package's file name, abr-pve-backup_<version>_<arch>.deb, such as 1.0.8+26.g0b90063."""
    return re.match(r"abr-pve-backup_([^_]+)_[^_]+\.deb$", os.path.basename(path)).group(1)


def dpkg_order(first, second):
    if first == second:
        return 0
    return -1 if subprocess.run(["dpkg", "--compare-versions", first, "lt", second]).returncode == 0 else 1


@case("control-package-upgrade", "a node with an older package is upgraded by the backup server before a backup",
      "control")
def control_package_upgrade(lab):
    # Ordered as dpkg orders them, which is how the backup server decides what is newer.
    packages = sorted(glob.glob(os.path.join(os.path.dirname(__file__), "..", "..", "build", "abr-pve-backup_*_*.deb")),
                      key=lambda path: functools.cmp_to_key(dpkg_order)(package_version(path)))
    if len(packages) < 2:
        raise LabError("build/ needs the current package and an older one")
    older, current = packages[-2], packages[-1]
    version = package_version(current)
    with vm_with_job(lab, "cpkg", "zfs") as vm:
        node = vm.node
        node.put(older, f"/tmp/{os.path.basename(older)}")
        node.sh(f"dpkg -i /tmp/{os.path.basename(older)} && rm -f /tmp/{os.path.basename(older)}", timeout=600)
        installed = node.sh("dpkg-query -W -f '${Version}' abr-pve-backup")
        lab.log(f"  {node.name} has abr-pve-backup {installed} now")
        vm.write("a", data_mib=32)
        vm.remember("1")
        first = backup(lab, vm, "backup on the downgraded node", "Full")
        if f"Installing abr-pve-backup {version} on node {node.name}" not in session_text(first):
            raise CheckFailed("the backup server did not say it upgraded the package")
        now = node.sh("dpkg-query -W -f '${Version}' abr-pve-backup")
        if now != version:
            raise CheckFailed(f"{node.name} has abr-pve-backup {now} after the backup, expected {version}")
        # PVE warns on every storage command when the plugin declares an older storage API than the node's.
        _, _, err = node.run("pvesm status", quiet=True)
        if "AbrPlugin" in err:
            raise CheckFailed(f"pvesm status on {node.name} warns about the storage plugin: {err.strip()}")
        restore_new(lab, vm, first, vm.expected["1"], "backup by the upgraded package", node.name,
                    lab.storages["zfs"]["name"], network=False)
        return notes_of(first)


def remove_package(lab, node, prerm=False):
    """Removes abr-pve-backup from a node, as on one that joined the cluster later, and lets the reload that pve-manager's
    trigger starts end, so that PVE's daemons run without the "abr" storage. With prerm, the package removed has a
    prerm, which keeps the storage for the other nodes, since they have the package, and names them."""
    out = node.sh("DEBIAN_FRONTEND=noninteractive apt-get remove -y -q abr-pve-backup 2>&1", timeout=600)
    time.sleep(10)
    lab.log(f"  {node.name} has no abr-pve-backup now")
    if not prerm:
        return
    note = re.search(r"abr-pve-backup: the abr storage stays in PVE's configuration, since nodes? (.*) still ha", out)
    others = [name for name in lab.nodes if name != node.name]
    if not note or sorted(note.group(1).split(", ")) != sorted(others):
        raise CheckFailed(f"the prerm on {node.name} did not keep the abr storage for {', '.join(others)}: {out[-600:]}")
    if not re.search(r"^abr: abr$", node.sh("cat /etc/pve/storage.cfg", quiet=True), re.MULTILINE):
        raise CheckFailed(f"the abr storage left the cluster's configuration when {node.name} lost the package")
    lab.log(f"  the prerm kept the abr storage for the nodes with the package: {', '.join(others)}")


def expect_installed(lab, session, node, label):
    if "Installing abr-pve-backup " not in session_text(session):
        raise CheckFailed(f"{label}: the backup server did not say it installed the package on {node.name}")
    installed = node.sh("dpkg-query -W -f '${Version}' abr-pve-backup")
    lab.log(f"  {label}: {node.name} has abr-pve-backup {installed} again")


@case("control-package-install", "backups and a restore that install the package on a node start their PVE task only "
      "once PVE's daemons have the abr storage; removing it keeps the storage for the other nodes", "control",
      "restore")
def control_package_install(lab):
    # pvedaemon and pveproxy stop their old workers 5 s after a reload, and a task started through an old worker fails
    # with "storage 'abr' does not exist". The node helper answers the install once no such worker is left.
    with vm_with_job(lab, "cpins", "lvmthin") as vm:
        node = vm.node
        vm.write("a", data_mib=32)
        vm.remember("1")
        sessions = []
        for attempt in (1, 2):
            # The package the backup server installed has the prerm; the one the node had may be older.
            remove_package(lab, node, prerm=attempt > 1)
            session = backup(lab, vm, f"full {attempt} on a node without the package", "Full", full=True)
            expect_installed(lab, session, node, f"full {attempt}")
            sessions.append(session)
        remove_package(lab, node, prerm=True)
        restored, _ = restore_new(lab, vm, sessions[-1], vm.expected["1"], "restore on a node without the package",
                                  node.name, lab.storages["lvmthin"]["name"], network=False)
        expect_installed(lab, restored, node, "restore")
        return notes_of(*sessions, restored)


@case("control-tool-killed", "abr-nbd-tool killed during an incremental to SMB: no mount stays, the next backup "
      "holds every change", "control", "smb")
def control_tool_killed(lab):
    with big_vm(lab, "ckill", repository="smb") as vm:
        vm.write("a", data_mib=256, seek_mib=0)
        first = backup(lab, vm, "full", "Full")
        vm.write("b", data_mib=768, seek_mib=512)
        vm.remember("2")
        session_id = lab.abr.start_job(vm.job)
        wait_for_text(lab, session_id, "drive-scsi1: incremental backup")
        time.sleep(8)
        vm.node.sh("pkill -9 -f '/usr/lib/abr/abr-nbd-tool'")
        failed = lab.abr.wait(session_id)
        if failed.get("state") != "failed":
            raise CheckFailed(f"the backup whose tool was killed ended {failed.get('state')}")
        lab.log(f"  incremental with the killed tool: {session_failure(failed)[:200]}")
        expect_clean(lab, vm.node, "killed tool")
        lab.abr.run("job", "edit", "--name", vm.job, "--bandwidth-limit", 0)
        again = lab.abr.run_job(vm.job)
        lab.log(f"  next backup: {again.get('resolved_backup_type')} ({again.get('resolved_backup_reason')})")
        restore_new(lab, vm, again, vm.expected["2"], "backup after the killed tool", vm.node.name,
                    lab.storages["lvmthin"]["name"], network=False)
        return notes_of(first, failed, again)


@case("control-provider-killed", "the vzdump task killed during an incremental: no device, process or mount stays, "
      "the backup server repairs what it left on the VM, and the next backup holds every change", "control")
def control_provider_killed(lab):
    with big_vm(lab, "cprov", repository="smb") as vm:
        node = vm.node
        vm.write("a", data_mib=256, seek_mib=0)
        first = backup(lab, vm, "full", "Full")
        vm.write("b", data_mib=768, seek_mib=512)
        vm.remember("2")
        before = qemu_state(vm)
        session_id = lab.abr.start_job(vm.job)
        upid = running_upid(lab, session_id)
        wait_for_text(lab, session_id, "drive-scsi1: incremental backup")
        time.sleep(8)
        node.sh(f"kill -9 {task_pid(upid)}")
        failed = lab.abr.wait(session_id)
        lab.log(f"  incremental with the killed task: {failed.get('state')}: {session_failure(failed)[:300]}")
        time.sleep(10)
        expect_clean(lab, node, "killed vzdump task")
        # A killed vzdump runs none of its clean-up: the VM keeps the lock backup, and QEMU keeps the snapshot access
        # and the fleecing images. The backup server has the node helper repair that once the task has ended.
        left = backup_leftovers(vm, before, lab.storages["lvmthin"]["name"])
        if left:
            raise CheckFailed(f"the killed vzdump task left {', '.join(left)}")
        lab.log("  the backup server repaired what the killed task left on the VM")
        lab.abr.run("job", "edit", "--name", vm.job, "--bandwidth-limit", 0)
        again = lab.abr.run_job(vm.job)
        lab.log(f"  next backup: {again.get('resolved_backup_type')} ({again.get('resolved_backup_reason')})")
        restore_new(lab, vm, again, vm.expected["2"], "backup after the killed task", node.name,
                    lab.storages["lvmthin"]["name"], network=False)
        return notes_of(first, failed, again)


def fleecing_images(node, storage, vmid):
    """The VM's fleecing images on a storage, as volume IDs."""
    listed = node.pvesh("get", f"/nodes/{node.name}/storage/{storage}/content", vmid=vmid) or []
    return sorted(str(item["volid"]) for item in listed if re.search(rf"\bvm-{vmid}-fleece-\d+", str(item["volid"])))


@case("control-fleecing-leftover", "fleecing images a vzdump killed before it recorded them left on the storage: the "
      "next backup removes them and completes", "control")
def control_fleecing_leftover(lab):
    with vm_with_job(lab, "cfleece", "lvmthin") as vm:
        node = vm.node
        storage = lab.storages["lvmthin"]["name"]
        vm.write("a", data_mib=64, seek_mib=0)
        vm.remember("1")
        # What a vzdump killed between allocating its fleecing images and recording them in the VM's config leaves:
        # images that no config names, which qemu-server never frees, so the next lvcreate of their names fails.
        for number in (0, 1):
            node.sh(f"pvesm alloc {storage} {vm.vmid} vm-{vm.vmid}-fleece-{number} 4M", quiet=True)
        left = fleecing_images(node, storage, vm.vmid)
        lab.log(f"  left-over fleecing images: {', '.join(left)}")
        session = backup(lab, vm, "after left-over images", "Full")
        match = re.search(r"(UPID:[^ ]+:)", session_text(session))
        if not match:
            raise LabError(f"session {session.get('id')} names no task")
        log = "\n".join(str(line.get("t", "")) for line in
                        node.pvesh("get", f"/nodes/{node.name}/tasks/{match.group(1)}/log", limit=5000) or [])
        removed = sorted(re.findall(r"removing fleecing image (\S+), which an interrupted backup left behind", log))
        if removed != left:
            raise CheckFailed(f"the provider removed {removed or 'no images'}, expected {left}")
        remaining = fleecing_images(node, storage, vm.vmid)
        if remaining:
            raise CheckFailed(f"fleecing images stay after the backup: {', '.join(remaining)}")
        restore_new(lab, vm, session, vm.expected["1"], "backup after left-over images", node.name, storage,
                    network=False)
        return notes_of(session)


@case("control-restore-killed", "the restore task killed while PVE copies a disk: no device, process, socket or VM "
      "stays", "control", "restore")
def control_restore_killed(lab):
    with vm_with_job(lab, "crkill", "lvmthin", data_gib=2) as vm:
        node = vm.node
        vm.write("a", data_mib=768, seek_mib=0)
        first = backup(lab, vm, "full", "Full")
        name = f"{vm.name}-rk"
        before = set(node.leftovers())
        restore_id = lab.abr.restore(point_of(first), "--new-name", name, "--target-inventory", lab.abr.inventory,
                                     "--target-host", node.name, "--datastore", lab.storages["lvmthin"]["name"],
                                     wait=False)
        restore_upid = running_upid(lab, restore_id, kind="qmrestore")
        target = int(re.search(r"to new VM (\d+)", session_text(lab.abr.session(restore_id))).group(1))
        wait_for_text(lab, restore_id, "drive-scsi1: PVE copies it")
        time.sleep(3)
        pid = task_pid(restore_upid)
        node.sh(f"kill -9 {pid}")
        killed = lab.abr.wait(restore_id)
        lab.log(f"  restore with the killed task: {killed.get('state')}: {session_failure(killed)[:200]}")
        time.sleep(10)
        left = [item for item in node.leftovers() if item not in before]
        kept_vm = lab.vm(target)
        # What an admin removes by hand, as root, so that the lab stays usable whatever the case finds.
        for item in left:
            if item.startswith("device "):
                node.run(f"nbd-client -d /dev/{item.split('/')[-1]}", check=False)
        node.run(f"rm -f /run/abr/restore-{pid}-*", check=False)
        if kept_vm:
            node.run(f"qm destroy {target} --purge 1 --skiplock 1 --destroy-unreferenced-disks 1", check=False,
                     timeout=600)
        if left or kept_vm:
            raise CheckFailed(f"the killed restore left {left}" + (f" and VM {target}, locked "
                              f"{kept_vm.get('lock') or 'not'}" if kept_vm else ""))
        lab.log(f"  killed restore task: nothing left on {node.name}, and VM {target} is gone")
        return notes_of(first, killed)


@case("control-revoked-token", "the inventory's API token removed in PVE: a clear failure, then a new setup",
      "control")
def control_revoked_token(lab):
    password = os.environ["PVE_ROOT_PASSWORD"]
    with vm_with_job(lab, "ctoken", "lvmthin") as vm:
        node = vm.node
        tokens = node.pvesh("get", "/access/users/abr@pve/token")
        inventory = next(i for i in lab.abr.items("inventory", "list") if i.get("name") == lab.abr.inventory)
        mine = [t["tokenid"] for t in tokens if inventory["id"].replace("-", "")[:12] in t["tokenid"]]
        if len(mine) != 1:
            raise LabError(f"cannot tell the inventory's token among {[t['tokenid'] for t in tokens]}")
        node.sh(f"pveum user token remove abr@pve {mine[0]}")
        try:
            failed = lab.abr.run_job(vm.job, expect=None)
            if failed.get("state") != "failed" or "API token" not in session_failure(failed):
                raise CheckFailed(f"with its token removed the backup ended {failed.get('state')}: "
                                  f"{session_failure(failed)[:200]}")
            lab.log(f"  backup without the token: {session_failure(failed)[:200]}")
        finally:
            lab.abr.run("inventory", "edit", "--name", lab.abr.inventory, "--password",
                        env={"ABR_INVENTORY_PASSWORD": password}, timeout=900)
        vm.write("a", data_mib=32)
        vm.remember("1")
        again = backup(lab, vm, "backup after the new setup", "Full")
        restore_new(lab, vm, again, vm.expected["1"], "backup after the new setup", node.name,
                    lab.storages["lvmthin"]["name"], network=False)
        return notes_of(failed, again)


@case("control-ha-migration", "a VM under HA migrated by the HA manager between backups", "control", "migrate")
def control_ha_migration(lab):
    with vm_with_job(lab, "cha", "rbd") as vm:
        source = vm.node.name
        target = lab.other_node(source).name
        sid = f"vm:{vm.vmid}"
        vm.node.sh(f"ha-manager add {sid} --state started")
        try:
            vm.write("a", data_mib=32)
            first = backup(lab, vm, "full under HA", "Full")
            vm.node.sh(f"ha-manager crm-command migrate {sid} {target}")
            deadline = time.monotonic() + 600
            while lab.vm(vm.vmid)["node"] != target or vm.status().get("status") != "running":
                if time.monotonic() > deadline:
                    raise LabError(f"HA did not migrate {sid} to {target}")
                time.sleep(5)
            vm.wait_agent()
            vm.write("b", data_mib=32)
            vm.remember("2")
            # A live migration on shared storage keeps the dirty bitmaps on PVE 9.2; the restore below shows that the
            # backup holds every change either way.
            second = lab.abr.run_job(vm.job)
            lab.log(f"  after the HA migration: {second.get('resolved_backup_type')}, disks {disk_kinds(second)}")
            if f"on node {target}" not in session_text(second):
                raise CheckFailed(f"the backup after the HA migration did not run on {target}")
        finally:
            lab.node(source).run(f"ha-manager remove {sid}", check=False)
        restore_new(lab, vm, second, vm.expected["2"], "point after the HA migration", source,
                    lab.storages["rbd"]["name"], network=False)
        return notes_of(first, second)


@case("control-no-agent", "a VM whose guest agent does not answer is backed up crash consistent", "control")
def control_no_agent(lab):
    with vm_with_job(lab, "cagent", "lvmthin") as vm:
        vm.write("a", data_mib=32)
        vm.remember("1")
        vm.guest("systemctl mask --runtime qemu-guest-agent >/dev/null; "
                 "nohup sh -c 'sleep 2; systemctl stop qemu-guest-agent' >/dev/null 2>&1 &")
        time.sleep(10)
        if vm.node.run(f"qm agent {vm.vmid} ping", check=False, quiet=True)[0] == 0:
            raise LabError("the guest agent still answers")
        session = backup(lab, vm, "backup without the agent", "Full")
        task = session_text(session)
        lab.log(f"  backup without the agent: completed, {len(session.get('warnings') or [])} warning(s)")
        vm.node.sh(f"qm stop {vm.vmid}")
        restore_new(lab, vm, session, vm.expected["1"], "crash-consistent backup", vm.node.name,
                    lab.storages["lvmthin"]["name"], network=False)
        return notes_of(session) + [{"agent_lines": [l for l in task.splitlines() if "agent" in l.lower()][:10]}]


@case("control-freeze-failed", "a guest whose freeze fails is backed up all the same, and thawed", "control")
def control_freeze_failed(lab):
    with vm_with_job(lab, "cfreeze", "lvmthin") as vm:
        vm.write("a", data_mib=32)
        vm.remember("1")
        vm.guest("mkdir -p /etc/qemu; printf '#!/bin/sh\\n[ \"$1\" = freeze ] && exit 1\\nexit 0\\n' > /etc/qemu/m5-hook; "
                 "chmod 755 /etc/qemu/m5-hook; printf '[general]\\nfsfreeze-hook=/etc/qemu/m5-hook\\n' > "
                 "/etc/qemu/qemu-ga.conf; nohup sh -c 'sleep 2; systemctl restart qemu-guest-agent' >/dev/null 2>&1 &")
        time.sleep(8)
        vm.wait_agent()
        session = backup(lab, vm, "backup with a failing freeze", "Full")
        freeze = [str(w.get("message", "")) for w in session.get("warnings") or [] if "freeze" in str(w)]
        if not freeze:
            raise CheckFailed("the backup with a failing freeze gave no warning about it")
        lab.log(f"  backup with a failing freeze: completed, warning {freeze[0][:160]}")
        code, out, _ = vm.guest("touch /var/lib/abr-m5-thawed && echo writable", check=False)
        if "writable" not in out:
            raise CheckFailed("the guest's file systems stayed frozen after the backup")
        vm.guest("rm -f /var/lib/abr-m5-thawed")
        restore_new(lab, vm, session, vm.expected["1"], "backup with a failing freeze", vm.node.name,
                    lab.storages["lvmthin"]["name"], network=False)
        return notes_of(session) + [{"freeze_lines": freeze[:10]}]


@case("control-node-unreachable", "a node the backup server cannot reach fails its run clearly; it works once it is "
      "back", "control")
def control_node_unreachable(lab):
    with vm_with_job(lab, "cnode", "zfs") as vm:
        node = vm.node
        vm.write("a", data_mib=32)
        first = backup(lab, vm, "full", "Full")
        server = node.sh("echo ${SSH_CLIENT%% *}").strip()
        rule = f"INPUT -s {server} -p tcp -m multiport --dports 22,8006 -j DROP"
        # The timer lifts the block even when this script loses the node; it is armed before the block.
        node.sh(f"systemd-run --quiet --unit abr-m5-unblock --on-active=150 /usr/sbin/iptables -D {rule}")
        node.sh(f"iptables -I {rule}")
        node.client.close()
        node.client = None
        lab.log(f"  {node.name} drops SSH and API traffic from {server} for 150 s")
        started = time.monotonic()
        failed = lab.abr.run_job(vm.job, expect=None, timeout=900)
        lab.log(f"  backup while {node.name} was unreachable: {failed.get('state')} after "
                f"{int(time.monotonic() - started)} s: {session_failure(failed)[:240]}")
        if failed.get("state") == "completed":
            raise CheckFailed(f"the backup on unreachable {node.name} completed")
        if node.name not in session_failure(failed) and node.address not in session_failure(failed):
            raise CheckFailed(f"the failure does not name {node.name}: {session_failure(failed)[:300]}")
        deadline = time.monotonic() + 240
        while True:
            try:
                node.run("true", quiet=True, timeout=20)
                break
            except LabError:
                if time.monotonic() > deadline:
                    raise
                time.sleep(10)
        node.run(f"iptables -D {rule}", check=False)
        node.run("systemctl stop abr-m5-unblock.timer", check=False)
        vm.write("b", data_mib=16)
        vm.remember("2")
        again = lab.abr.run_job(vm.job)
        restore_new(lab, vm, again, vm.expected["2"], f"backup once {node.name} is back", node.name,
                    lab.storages["zfs"]["name"], network=False)
        return notes_of(first, failed, again)


def repository_address(lab, key):
    """The host and the TCP ports a node reaches a repository of the config on."""
    info = lab.abr.run("repo", "info", "--name", lab.repository(key))
    if info.get("type") == "s3":
        endpoint = urllib.parse.urlsplit(str(info.get("endpoint_url") or ""))
        return endpoint.hostname, str(endpoint.port or (443 if endpoint.scheme == "https" else 80))
    return str(info.get("server") or ""), "139,445"


def tasks_since(node, typefilter, since, vmid=None):
    """The UPIDs of the node's tasks of a type that started at or after since, by the node's clock."""
    params = {"typefilter": typefilter, "since": since, "limit": 100}
    if vmid:
        params["vmid"] = vmid
    return [str(item.get("upid")) for item in node.pvesh("get", f"/nodes/{node.name}/tasks", **params) or []]


def expect_refused(lab, session, what, node, repository):
    """A session that failed before its PVE task started, because the node could not reach the repository."""
    reason = session_failure(session)
    lab.log(f"  {what}: {session.get('state')}: {reason[:240]}")
    if session.get("state") != "failed":
        raise CheckFailed(f"{what} ended {session.get('state')}, expected failed")
    if f"Node {node.name} cannot reach repository {repository}" not in reason:
        raise CheckFailed(f"{what} does not say that {node.name} cannot reach {repository}: {reason[:300]}")


@case("control-repository-unreachable", "backups and restores whose node cannot reach the repository fail before their "
      "PVE task starts, naming the node and the cause; the next backup is incremental", "control")
def control_repository_unreachable(lab):
    notes = []
    for key in ("smb", "s3"):
        repository = lab.repository(key)
        with vm_with_job(lab, f"crepo{key}", "lvmthin", repository_key=key) as vm:
            node = vm.node
            storage = lab.storages["lvmthin"]["name"]
            vm.write("a", data_mib=16)
            vm.remember("1")
            first = backup(lab, vm, f"{key}: full", "Full")
            host, ports = repository_address(lab, key)
            rule = f"OUTPUT -d {host} -p tcp -m multiport --dports {ports} -j DROP"
            # The timer lifts the block even when this script stops; it is armed before the block.
            node.sh(f"systemd-run --quiet --unit abr-m5-unblock-repo --on-active=1200 /usr/sbin/iptables -D {rule}")
            node.sh(f"iptables -I {rule}")
            lab.log(f"  {node.name} drops its traffic to {repository} at {host}, TCP {ports}")
            try:
                since = int(node.sh("date +%s").strip())
                started = time.monotonic()
                failed = lab.abr.run_job(vm.job, expect=None, timeout=900)
                expect_refused(lab, failed, f"{key}: backup after {int(time.monotonic() - started)} s", node,
                               repository)
                if tasks_since(node, "vzdump", since, vm.vmid):
                    raise CheckFailed(f"{key}: the backup started vzdump: {tasks_since(node, 'vzdump', since)}")
                if fleecing_images(node, storage, vm.vmid):
                    raise CheckFailed(f"{key}: the backup made fleecing images {fleecing_images(node, storage, vm.vmid)}")

                name = f"{vm.name}-unreachable"
                refused = lab.abr.restore(point_of(first), "--new-name", name, "--target-inventory",
                                          lab.abr.inventory, "--target-host", node.name, "--datastore", storage,
                                          expect="failed", timeout=900)
                expect_refused(lab, refused, f"{key}: restore to a new VM", node, repository)
                if any(str(item.get("name")) == name for item in lab.vms().values()):
                    raise CheckFailed(f"{key}: the restore created VM {name}")

                refused = lab.abr.restore(point_of(first), "--in-place", "--force", expect="failed", timeout=900)
                expect_refused(lab, refused, f"{key}: restore in place", node, repository)
                if vm.status().get("status") != "running":
                    raise CheckFailed(f"{key}: the in-place restore stopped VM {vm.vmid}")
                if tasks_since(node, "qmrestore", since):
                    raise CheckFailed(f"{key}: a restore started qmrestore: {tasks_since(node, 'qmrestore', since)}")
                left = node.leftovers()
                if left:
                    raise CheckFailed(f"{key}: the refused runs left {left}")
            finally:
                node.run(f"iptables -D {rule}", check=False)
                node.run("systemctl stop abr-m5-unblock-repo.timer", check=False)

            vm.write("b", data_mib=8)
            vm.remember("2")
            again = backup(lab, vm, f"{key}: once the repository is reachable", "Incremental")
            restore_new(lab, vm, again, vm.expected["2"], f"{key}: the incremental", node.name, storage,
                        network=False)
            notes += notes_of(first, failed, again)
    return notes
