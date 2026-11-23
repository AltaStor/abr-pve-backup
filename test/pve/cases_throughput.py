# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
# Restore throughput: one data disk with 2 GiB of random data restored from S3 and from SMB, each timed from the
# session's log, against qemu-img copying the same disk from a raw file to the same storage.
#
# The chunk cache of the restore cannot be turned off at run time, so its share is not measured here.

from datetime import datetime

from cases import case
from steps import backup, restore_new, vm_with_job

DATA_MIB = 2048


def copy_seconds(session):
    """Seconds PVE spent copying each disk of a restore, from the session's log: {"scsi1": 12.3, ...}."""
    marks = []
    for entry in session.get("logs") or []:
        message = str(entry.get("message", ""))
        if ": PVE copies it" in message or " completed: " in message:
            when = datetime.fromisoformat(entry["timestamp"])
            drive = message.split(":")[0].replace("drive-", "") if "PVE copies" in message else None
            marks.append((drive, when))
    times = {}
    for (drive, start), (_, end) in zip(marks, marks[1:]):
        if drive:
            times[drive] = round((end - start).total_seconds(), 1)
    return times


@case("restore-throughput", "restore speed of one disk from S3 and SMB, against qemu-img from a raw file",
      "throughput", "restore")
def restore_throughput(lab):
    key = "lvmthin"
    storage = lab.storages[key]["name"]
    with vm_with_job(lab, "tput", key, data_gib=4) as vm:
        node = vm.node
        vm.write("a", data_mib=DATA_MIB, seek_mib=0, files=0)
        vm.remember("1")
        on_s3 = backup(lab, vm, "full to S3", "Full")
        smb_job = vm.job + "-smb"
        lab.abr.create_job(smb_job, vm.name, lab.repository("smb"))
        vm.job, s3_job = smb_job, vm.job
        on_smb = backup(lab, vm, "full to SMB", "Full")
        vm.job = s3_job
        notes = []
        for label, session in (("S3", on_s3), ("SMB", on_smb)):
            restored, _ = restore_new(lab, vm, session, vm.expected["1"], f"restore from {label}", node.name,
                                      storage, network=False)
            seconds = copy_seconds(restored)
            data = seconds.get("scsi1")
            lab.log(f"  restore from {label}: data disk (4 GiB, {DATA_MIB} MiB written) in {data} s, "
                    f"{round(4096 / data, 1) if data else '?'} MiB/s; system disk in {seconds.get('scsi0')} s")
            notes.append({"repository": label, "copy_seconds": seconds})
        notes.append({"repository": "qemu-img from a raw file", "copy_seconds": {"scsi1": baseline(lab, vm, storage)}})
        lab.log(f"  qemu-img from a raw file: data disk in {notes[-1]['copy_seconds']['scsi1']} s")
        return notes


def baseline(lab, vm, storage):
    """Seconds qemu-img takes to copy the data disk from a raw file on directory storage to a new volume of the
    storage, with the page cache dropped first."""
    node = vm.node
    volume = vm.config()["scsi1"].split(",")[0]
    source = node.sh(f"pvesm path {volume}").strip()
    directory = lab.storages["qcow2"]["name"]
    folder = node.pvesh("get", f"/storage/{directory}")["path"]
    raw = f"{folder}/abr-m5-baseline-{vm.vmid}.raw"
    target = f"vm-{vm.vmid}-disk-9"
    try:
        node.sh(f"dd if={source} of={raw} bs=4M status=none conv=sparse", timeout=900)
        node.sh(f"pvesm alloc {storage} {vm.vmid} {target} 4G")
        path = node.sh(f"pvesm path {storage}:{target}").strip()
        out = node.sh(f"sync; echo 3 > /proc/sys/vm/drop_caches; s=$(date +%s.%N); "
                      f"qemu-img convert -n -f raw -O raw -T none {raw} {path}; e=$(date +%s.%N); "
                      f"awk \"BEGIN {{print $e - $s}}\"", timeout=900)
        return round(float(out.strip()), 1)
    finally:
        node.run(f"pvesm free {storage}:{target}", check=False)
        node.run(f"rm -f {raw}", check=False)
