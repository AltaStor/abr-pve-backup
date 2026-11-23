# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
# Steps the test cases share: a test VM with its job, backups whose kind is checked, and restores checked inside the
# restored guest.

import contextlib
import re

from lab import CheckFailed, LabError, session_text
from testvm import TestVm, check_restored, destroy, restored_vmid


@contextlib.contextmanager
def vm_with_job(lab, tag, storage_key, repository_key="s3", node_name=None, job_args=(), job_env=None, **vm_args):
    """A running test VM and a job of its own named M5-<tag>; the VM goes away afterwards, the job and backups stay."""
    vm = TestVm.create(lab, tag, storage_key, node_name=node_name, **vm_args)
    vm.job = f"M5-{tag}"
    try:
        vm.start()
        lab.abr.create_job(vm.job, vm.name, lab.repository(repository_key), *job_args, env=job_env)
        yield vm
    finally:
        if not getattr(lab, "keep", False):
            for resource in list(lab.vms().values()):
                name = str(resource.get("name", ""))
                if name == vm.name or name.startswith(vm.name + "-r"):
                    destroy(lab, int(resource["vmid"]))


def disk_kinds(session):
    """How each disk was backed up, {"scsi1": "incremental", ...}, from the session's log."""
    kinds = {}
    for line in session_text(session).splitlines():
        match = re.match(r"drive-([\w-]+): (full|incremental) backup done", line)
        if match:
            kinds[match.group(1)] = match.group(2)
    return kinds


def backup(lab, vm, label, kind, full=False, synthetic=False, disks=None, expect="completed"):
    """Runs the VM's job and checks the session's kind: Full or Incremental; disks checks the kind of single disks."""
    session = lab.abr.run_job(vm.job, full=full, synthetic=synthetic, expect=expect)
    if expect != "completed":
        return session
    resolved = str(session.get("resolved_backup_type") or "")
    if kind == "Full" and "Full" not in resolved or kind == "Incremental" and resolved != "Incremental":
        raise CheckFailed(f"{label}: backup was {resolved} ({session.get('resolved_backup_reason')}), "
                          f"expected {kind}")
    kinds = disk_kinds(session)
    for drive, expected in (disks or {}).items():
        if kinds.get(drive) != expected:
            raise CheckFailed(f"{label}: disk {drive} was backed up {kinds.get(drive)}, expected {expected}")
    session["point_label"] = label
    return session


def point_of(session):
    point = session.get("restore_point_id")
    if not point:
        raise LabError(f"backup session {session.get('id')} registered no restore point")
    return point


def restore_new(lab, vm, session, expected, label, node, storage, extra=(), check=True, network=True, env=None):
    """Restores a backup session's point as a new VM abr-m5-<tag>-r<n> and checks it inside the guest."""
    vm.restores = getattr(vm, "restores", 0) + 1
    name = f"{vm.name}-r{vm.restores}"
    restored = lab.abr.restore(point_of(session), "--new-name", name, "--target-inventory", lab.abr.inventory,
                               "--target-host", node, "--datastore", storage, *extra, env=env)
    vmid = restored_vmid(lab, restored, name)
    lab.log(f"  {label}: restored as VM {vmid} {name} on {node}, {storage}")
    if check:
        check_restored(lab, vmid, expected, label, network=network)
    return restored, vmid


def storage_on(lab, storage_key, node_name):
    """The storage of the config for a node: the storage itself when it is shared, or a local one of that node."""
    storage = lab.storages[storage_key]
    if storage.get("shared") or storage.get("node") == node_name:
        return storage["name"]
    for key, other in lab.storages.items():
        if other.get("node") == node_name and not other.get("format"):
            return other["name"]
    raise LabError(f"no storage of the config holds VM disks on {node_name}")


def notes_of(*sessions):
    """Durations and sizes of sessions, for the results."""
    notes = []
    for session in sessions:
        notes.append({"session": session.get("id"), "type": session.get("type"),
                      "kind": session.get("resolved_backup_type"), "started": session.get("started_at"),
                      "finished": session.get("finished_at"), "read": session.get("processed_bytes"),
                      "stored": session.get("transferred_bytes")})
    return notes
