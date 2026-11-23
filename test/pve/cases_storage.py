# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
# One case per VM storage of the config: a VM whose disks and fleecing images are on that storage is backed up in full
# and incrementally, the incremental is restored to the same storage on the same node, and the full to the other node,
# on the same storage when it is shared. A storage type counts as supported once these pass.

from cases import case
from steps import backup, notes_of, restore_new, storage_on, vm_with_job

STORAGES = ("lvmthin", "qcow2", "zfs", "rbd", "iscsi-lvm", "zfs-iscsi")


def storage_case(key):
    def run(lab):
        with vm_with_job(lab, f"st-{key}", key) as vm:
            node = vm.node.name
            other = lab.other_node(node).name
            vm.write("a", data_mib=128)
            first = vm.remember("first")
            full = backup(lab, vm, "full", "Full")
            vm.write("b", data_mib=64)
            second = vm.remember("second")
            incremental = backup(lab, vm, "incremental", "Incremental", disks={"scsi0": "incremental",
                                                                                "scsi1": "incremental"})
            restore_new(lab, vm, incremental, second, "incremental to the same node", node,
                        lab.storages[key]["name"])
            restore_new(lab, vm, full, first, "full to the other node", other, storage_on(lab, key, other))
            return notes_of(full, incremental)
    return run


for key in STORAGES:
    case(f"storage-{key}", f"backup on {key} and restores to it, on both nodes", "storage")(storage_case(key))
