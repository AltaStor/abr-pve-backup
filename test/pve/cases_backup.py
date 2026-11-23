# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
# Backups: chains of fulls and incrementals on each repository type, encryption and immutability, stopped VMs, and
# the events after which a disk must be backed up in full: a restart, a resize, a new disk, a migration.

import secrets

from cases import case
from lab import CheckFailed, session_text
from steps import backup, disk_kinds, notes_of, point_of, restore_new, storage_on, vm_with_job
from testvm import free_vmid


def ran_vzdump(session):
    return "Started vzdump task" in session_text(session)


def expect_text(session, text, label):
    if text not in session_text(session):
        raise CheckFailed(f"{label}: the session does not say '{text}'")


@case("backup-chain", "full, incremental, one with no changes, synthetic full and incremental on S3", "backup")
def backup_chain(lab):
    with vm_with_job(lab, "chain", "lvmthin") as vm:
        node, storage = vm.node.name, lab.storages["lvmthin"]["name"]
        vm.write("a", data_mib=96)
        vm.remember("1")
        first = backup(lab, vm, "full", "Full")
        vm.write("b", data_mib=48)
        vm.remember("2")
        second = backup(lab, vm, "incremental", "Incremental")
        third = backup(lab, vm, "incremental with no changes", "Incremental", disks={"scsi1": "incremental"})
        if int(third.get("transferred_bytes") or 0) > 16 << 20:
            raise CheckFailed(f"incremental with no changes stored {third.get('transferred_bytes')} bytes")
        synthetic = lab.abr.run_job(vm.job, synthetic=True)
        if "Synthetic" not in str(synthetic.get("resolved_backup_type")) + str(synthetic.get("resolved_backup_reason")):
            raise CheckFailed(f"synthetic full ran as {synthetic.get('resolved_backup_type')}")
        vm.write("c", data_mib=32)
        vm.remember("5")
        fifth = backup(lab, vm, "incremental after the synthetic full", "Incremental",
                       disks={"scsi0": "incremental", "scsi1": "incremental"})
        restore_new(lab, vm, third, vm.expected["2"], "third backup of the chain", node, storage)
        restore_new(lab, vm, synthetic, vm.expected["2"], "synthetic full", node, storage, network=False)
        restore_new(lab, vm, fifth, vm.expected["5"], "incremental on the synthetic full", node, storage)
        return notes_of(first, second, third, synthetic, fifth)


@case("backup-smb", "full and incremental on an SMB repository through the backup server, restored", "backup", "smb")
def backup_smb(lab):
    with vm_with_job(lab, "smb", "lvmthin", repository_key="smb") as vm:
        vm.write("a", data_mib=96)
        vm.remember("1")
        first = backup(lab, vm, "full", "Full")
        vm.write("b", data_mib=48)
        vm.remember("2")
        second = backup(lab, vm, "incremental", "Incremental", disks={"scsi1": "incremental"})
        other = lab.other_node(vm.node.name).name
        restore_new(lab, vm, second, vm.expected["2"], "incremental to the other node", other,
                    lab.storages["zfs"]["name"])
        restore_new(lab, vm, first, vm.expected["1"], "full to the same node", vm.node.name,
                    lab.storages["lvmthin"]["name"], network=False)
        return notes_of(first, second)


@case("backup-encrypted", "an encrypted chain on SMB, a new key that starts a full, restores with both keys",
      "backup", "smb")
def backup_encrypted(lab):
    key1, key2 = secrets.token_urlsafe(24), secrets.token_urlsafe(24)
    with vm_with_job(lab, "enc", "lvmthin", repository_key="smb", job_args=("--set-encryption",),
                     job_env={"ABR_ENCRYPTION_KEY": key1}) as vm:
        node, storage = vm.node.name, lab.storages["lvmthin"]["name"]
        vm.write("a", data_mib=64)
        vm.remember("1")
        first = backup(lab, vm, "encrypted full", "Full")
        vm.write("b", data_mib=32)
        vm.remember("2")
        second = backup(lab, vm, "encrypted incremental", "Incremental")
        lab.abr.run("job", "edit", "--name", vm.job, "--set-encryption", env={"ABR_ENCRYPTION_KEY": key2})
        vm.write("c", data_mib=32)
        vm.remember("3")
        third = backup(lab, vm, "backup with the new key", "Full")
        if third.get("resolved_backup_reason") != "EncryptionKeyChanged":
            raise CheckFailed(f"backup after a new key ran for {third.get('resolved_backup_reason')}, "
                              f"expected EncryptionKeyChanged")
        restore_new(lab, vm, second, vm.expected["2"], "incremental with the first key", node, storage)
        restore_new(lab, vm, third, vm.expected["3"], "full with the second key", node, storage, network=False)
        # A point whose job is gone takes its key from --encryption-key.
        lab.abr.run("job", "delete", "--name", vm.job, "--yes")
        restore_new(lab, vm, first, vm.expected["1"], "full of a deleted job, with the key given", node, storage,
                    extra=("--encryption-key",), network=False, env={"ABR_ENCRYPTION_KEY": key1})
        return notes_of(first, second, third)


@case("backup-immutable", "a chain on S3 with Object Lock: points locked, restored, a deletion only scheduled",
      "backup")
def backup_immutable(lab):
    with vm_with_job(lab, "lock", "lvmthin", repository_key="s3_locked") as vm:
        vm.write("a", data_mib=64)
        vm.remember("1")
        first = backup(lab, vm, "full", "Full")
        vm.write("b", data_mib=32)
        vm.remember("2")
        second = backup(lab, vm, "incremental", "Incremental")
        points = lab.abr.points(vm.job)
        unheld = [p["id"] for p in points if not p.get("immutability_expires_at")]
        if unheld:
            raise CheckFailed(f"restore points {unheld} carry no Object Lock date")
        restore_new(lab, vm, second, vm.expected["2"], "incremental", vm.node.name, lab.storages["lvmthin"]["name"])
        # Deleting a locked chain removes nothing: the points wait for their lock to end, and are not restored
        # meanwhile.
        job_id = lab.abr.job(vm.job)["id"]
        chain = next(c for c in lab.abr.items("backup", "list") if (c.get("job") or {}).get("id") == job_id)
        deleted = lab.abr.run("backup", "delete", "--id", chain["id"], check=False)
        lab.log(f"  deleting the locked chain: {str(deleted.get('message') or deleted.get('error') or '')[:200]}")
        after = lab.abr.points(vm.job)
        if len(after) != len(points):
            raise CheckFailed(f"deleting the locked chain removed {len(points) - len(after)} restore point(s)")
        waiting = [p["id"] for p in after if not p.get("deletion_requested_at")]
        if waiting:
            raise CheckFailed(f"restore points {waiting} are not marked for deletion after the delete")
        refused = lab.abr.run("restore", "start", "--restore-point", point_of(first), "--new-name",
                              f"{vm.name}-rx", "--target-inventory", lab.abr.inventory, "--target-host",
                              vm.node.name, "--datastore", lab.storages["lvmthin"]["name"], check=False)
        if not refused.get("returncode"):
            raise CheckFailed("a restore point waiting for deletion was restored")
        return notes_of(first, second) + [{"locked_until": [p.get("immutability_expires_at") for p in points]}]


@case("backup-stopped", "a stopped VM: a full, then points without changes, and vzdump after what may change it",
      "backup")
def backup_stopped(lab):
    with vm_with_job(lab, "stopped", "lvmthin") as vm:
        node = vm.node
        vm.write("a", data_mib=64)
        vm.remember("1")
        vm.shutdown()
        first = backup(lab, vm, "first backup of a stopped VM", "Full")
        skipped = backup(lab, vm, "unchanged stopped VM", "Incremental")
        if ran_vzdump(skipped):
            raise CheckFailed("an unchanged stopped VM was read again by vzdump")
        expect_text(skipped, "has not run since its backup", "unchanged stopped VM")
        restore_new(lab, vm, skipped, vm.expected["1"], "point without changes", node.name,
                    lab.storages["lvmthin"]["name"], network=False)

        def changed(label, change, *reasons):
            change()
            session = lab.abr.run_job(vm.job)
            if not ran_vzdump(session):
                raise CheckFailed(f"{label}: the backup did not run vzdump")
            if not any(reason in session_text(session) for reason in reasons):
                raise CheckFailed(f"{label}: the session gives none of the reasons {reasons}")
            again = lab.abr.run_job(vm.job)
            if ran_vzdump(again):
                raise CheckFailed(f"{label}: the backup after the vzdump run read the VM again")
            lab.log(f"  {label}: vzdump ran once, then a point without changes")
            return session

        def start_stop():
            vm.start()
            vm.shutdown()

        sessions = [
            changed("started and stopped from the shell", start_stop, "the node's task history shows"),
            changed("configuration edited", lambda: node.sh(f"qm set {vm.vmid} --description m5-edited"),
                    "its configuration changed"),
            changed("firewall settings edited",
                    lambda: node.sh(f"pvesh set /nodes/{node.name}/qemu/{vm.vmid}/firewall/options --log_level_in info"),
                    "its firewall settings changed"),
        ]
        node.sh(f"qm snapshot {vm.vmid} m5snap")
        lab.abr.run_job(vm.job)
        sessions.append(changed("rolled back to a snapshot", lambda: node.sh(f"qm rollback {vm.vmid} m5snap"),
                                "the node's task history shows", "its configuration changed"))
        lab.abr.run("job", "edit", "--name", vm.job, "--unchanged-stopped-vm", "full")
        forced = lab.abr.run_job(vm.job)
        if not ran_vzdump(forced):
            raise CheckFailed("with --unchanged-stopped-vm full the backup did not run vzdump")
        expect_text(forced, "backs up stopped VMs with vzdump every time", "job option")
        return notes_of(first, skipped, *sessions, forced)


@case("backup-restart", "a VM restarted between backups: its disks lose their bitmaps and are backed up in full",
      "backup")
def backup_restart(lab):
    with vm_with_job(lab, "restart", "lvmthin") as vm:
        vm.write("a", data_mib=64)
        first = backup(lab, vm, "full", "Full")
        vm.node.sh(f"qm stop {vm.vmid} && qm start {vm.vmid}", timeout=300)
        vm.wait_agent()
        vm.write("b", data_mib=32)
        vm.remember("2")
        second = backup(lab, vm, "after a restart", "Full", disks={"scsi0": "full", "scsi1": "full"})
        if second.get("resolved_backup_reason") != "IncrementalFallbackToFull":
            raise CheckFailed(f"after a restart the reason was {second.get('resolved_backup_reason')}")
        expect_text(second, "PVE no longer had the dirty bitmap", "after a restart")
        vm.write("c", data_mib=16)
        vm.remember("3")
        third = backup(lab, vm, "incremental after the restart", "Incremental", disks={"scsi1": "incremental"})
        restore_new(lab, vm, third, vm.expected["3"], "incremental after the restart", vm.node.name,
                    lab.storages["lvmthin"]["name"])
        return notes_of(first, second, third)


@case("backup-resize-add", "a disk resized and a disk added: those two in full, the rest incremental", "backup")
def backup_resize_add(lab):
    with vm_with_job(lab, "resize", "lvmthin") as vm:
        storage = lab.storages["lvmthin"]["name"]
        vm.write("a", data_mib=64)
        first = backup(lab, vm, "full", "Full")
        vm.node.sh(f"qm disk resize {vm.vmid} scsi1 +1G && qm set {vm.vmid} --scsi2 {storage}:1,discard=on")
        vm.guest("for d in /sys/class/block/sd*/device/rescan; do echo 1 > $d; done; udevadm settle; "
                 "for i in $(seq 1 30); do test -b /dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi2 && exit 0; "
                 "sleep 1; done; exit 1")
        vm.write("b", data_mib=64, seek_mib=1500)
        vm.write("c", data_mib=64, drive="scsi2")
        vm.remember("2")
        second = backup(lab, vm, "after resize and add", "Incremental",
                        disks={"scsi0": "incremental", "scsi1": "full", "scsi2": "full"})
        vm.write("d", data_mib=16, drive="scsi2")
        vm.remember("3")
        third = backup(lab, vm, "incremental after them", "Incremental",
                       disks={"scsi1": "incremental", "scsi2": "incremental"})
        restore_new(lab, vm, second, vm.expected["2"], "point with the resized and the new disk", vm.node.name,
                    storage, network=False)
        restore_new(lab, vm, third, vm.expected["3"], "incremental after them", vm.node.name, storage)
        return notes_of(first, second, third)


@case("backup-migrate", "a VM on shared storage migrated live between backups and back, each point restored",
      "backup", "migrate")
def backup_migrate(lab):
    with vm_with_job(lab, "migrate", "rbd") as vm:
        source = vm.node.name
        target = lab.other_node(source).name
        vm.write("a", data_mib=64)
        first = backup(lab, vm, "full", "Full")
        vm.node.sh(f"qm migrate {vm.vmid} {target} --online 1", timeout=900)
        vm.write("b", data_mib=32)
        vm.remember("2")
        # PVE 9.2 takes the dirty bitmaps along when the disks stay on shared storage; earlier releases lost them.
        # Either way the restore of this point below must hold every change.
        second = lab.abr.run_job(vm.job)
        lab.log(f"  after a live migration: {second.get('resolved_backup_type')}, disks {disk_kinds(second)}")
        if f"on node {target}" not in session_text(second):
            raise CheckFailed(f"the backup after the migration did not run on {target}")
        vm.write("c", data_mib=16)
        vm.remember("3")
        third = backup(lab, vm, "incremental on the new node", "Incremental", disks={"scsi1": "incremental"})
        vm.node.sh(f"qm migrate {vm.vmid} {source} --online 1", timeout=900)
        vm.write("d", data_mib=16)
        vm.remember("4")
        fourth = lab.abr.run_job(vm.job)
        lab.log(f"  after migrating back: {fourth.get('resolved_backup_type')}, disks {disk_kinds(fourth)}")
        storage = lab.storages["rbd"]["name"]
        restore_new(lab, vm, second, vm.expected["2"], "point after the migration", source, storage, network=False)
        restore_new(lab, vm, third, vm.expected["3"], "incremental on the new node", source, storage, network=False)
        restore_new(lab, vm, fourth, vm.expected["4"], "point after migrating back", target, storage)
        # A stopped VM that moved to another node since its last backup is read again by vzdump.
        vm.shutdown()
        lab.abr.run_job(vm.job)
        skipped = lab.abr.run_job(vm.job)
        if ran_vzdump(skipped):
            raise CheckFailed("an unchanged stopped VM was read again by vzdump")
        vm.node.sh(f"qm migrate {vm.vmid} {target}", timeout=900)
        moved = lab.abr.run_job(vm.job)
        if not ran_vzdump(moved):
            raise CheckFailed("a stopped VM that moved to another node was not read again by vzdump")
        expect_text(moved, f"it moved from node {source} to node {target}", "stopped VM moved")
        return notes_of(first, second, third, fourth, skipped, moved)


@case("backup-migrate-local", "a VM migrated live with its local disks to another node's storage between backups",
      "backup", "migrate")
def backup_migrate_local(lab):
    with vm_with_job(lab, "migloc", "lvmthin") as vm:
        source = vm.node.name
        target = lab.other_node(source).name
        storage = storage_on(lab, "lvmthin", target)
        vm.write("a", data_mib=64)
        first = backup(lab, vm, "full", "Full")
        vm.node.sh(f"qm migrate {vm.vmid} {target} --online 1 --with-local-disks 1 --targetstorage {storage}",
                   timeout=1800)
        vm.write("b", data_mib=32)
        vm.remember("2")
        second = lab.abr.run_job(vm.job)
        lab.log(f"  after migrating with local disks: {second.get('resolved_backup_type')}, "
                f"disks {disk_kinds(second)}")
        if f"on node {target}" not in session_text(second):
            raise CheckFailed(f"the backup after the migration did not run on {target}")
        vm.write("c", data_mib=16)
        vm.remember("3")
        third = backup(lab, vm, "incremental on the new node", "Incremental", disks={"scsi1": "incremental"})
        restore_new(lab, vm, second, vm.expected["2"], "point after the migration", target, storage, network=False)
        restore_new(lab, vm, third, vm.expected["3"], "incremental on the new node", source,
                    lab.storages["lvmthin"]["name"])
        return notes_of(first, second, third)


@case("backup-uefi-tpm", "a UEFI VM with EFI disk and TPM state: TPM in full every time, restored and booted",
      "backup")
def backup_uefi_tpm(lab):
    with vm_with_job(lab, "uefi", "lvmthin", uefi=True) as vm:
        vm.write("a", data_mib=32)
        first = backup(lab, vm, "full", "Full")
        vm.write("b", data_mib=16)
        vm.remember("2")
        second = backup(lab, vm, "incremental", "Incremental",
                        disks={"efidisk0": "incremental", "scsi1": "incremental", "tpmstate0-backup": "full"})
        other = lab.other_node(vm.node.name).name
        restored, vmid = restore_new(lab, vm, second, vm.expected["2"], "UEFI VM to the other node", other,
                                     lab.storages["zfs"]["name"])
        return notes_of(first, second)


@case("backup-refused-in-pve", "a backup or restore on the abr storage started in PVE itself is refused", "backup",
      "control")
def backup_refused_in_pve(lab):
    with vm_with_job(lab, "refused", "lvmthin") as vm:
        node = vm.node
        rc, out, err = node.run(f"vzdump {vm.vmid} --storage abr --mode snapshot --remove 0", check=False,
                                timeout=600)
        if rc == 0 or "from AltaStor" not in out + err:
            raise CheckFailed(f"vzdump to the abr storage from the shell was not refused: {(out + err)[-300:]}")
        target = free_vmid(lab)
        try:
            rc, out, err = node.run(f"qmrestore abr:backup/{vm.vmid}/qemu-1700000000 {target} --unique 1",
                                    check=False, timeout=600)
        finally:
            # PVE keeps what a failed restore of an external archive made, here an empty VM config.
            if lab.vm(target):
                node.run(f"qm destroy {target} --purge 1 --skiplock 1", check=False)
        if rc == 0 or "from AltaStor" not in out + err:
            raise CheckFailed(f"qmrestore from the abr storage was not refused: {(out + err)[-300:]}")
        lab.log("  vzdump and qmrestore on the abr storage from the shell were refused")
        node.run(f"qm unlock {vm.vmid}", check=False)
