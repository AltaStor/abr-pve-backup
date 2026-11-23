# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
# Test VMs: a Debian cloud image prepared once with the QEMU guest agent, VMs made from it on any storage, writes
# inside the guest, and the state a restore must bring back, taken inside the guest by the agent.
#
# A test VM has a system disk (scsi0) from the image and a raw data disk (scsi1) that no file system uses, or more: the
# tests write random blocks to them and the checksum of each is the whole device. Files with a manifest under /var/lib/abr-m5 cover
# the system disk's file system.

import json
import shlex
import time
import zlib

from lab import CheckFailed, LabError

NAME_PREFIX = "abr-m5-"
DISK_ID = "/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-"
FILES = "/var/lib/abr-m5"

# First boot of the cloud image: install the agent, take DHCP on any adapter by its MAC address so that restored VMs
# with new addresses get their own leases, leave cloud-init off for the VMs made from the image, and power off.
USER_DATA = """#cloud-config
package_update: true
packages: [qemu-guest-agent]
chpasswd:
  expire: false
  users: [{name: root, password: %(password)s, type: text}]
ssh_pwauth: true
runcmd:
  - rm -f /etc/netplan/*.yaml
  - printf '[Match]\\nName=en* eth*\\n\\n[Network]\\nDHCP=ipv4\\n\\n[DHCPv4]\\nClientIdentifier=mac\\n' > /etc/systemd/network/10-abr-m5.network
  - systemctl enable systemd-networkd
  - touch /etc/cloud/cloud-init.disabled
  - truncate -s 0 /etc/machine-id
  - rm -f /var/lib/dbus/machine-id
  - fstrim -av
  - poweroff
"""


def prepare_image(lab, password, force=False):
    """Makes the test image on every node's import storage, from the cloud image the config names."""
    image = lab.config["image"]
    log = lab.log
    paths = {}
    for node_name, storage in image["import"].items():
        node = lab.node(node_name)
        paths[node_name] = node.sh(f"pvesm path {storage}:import/{image['file']}").strip()
    first_name = image["snippets"]["node"]
    first = lab.node(first_name)
    if not force and all(lab.node(n).run(f"test -s {p}", check=False)[0] == 0 for n, p in paths.items()):
        log("test image is on every node already")
        return
    if force or first.run(f"test -s {paths[first_name]}", check=False)[0] != 0:
        build_image(lab, first, paths[first_name], password)
    for node_name, path in paths.items():
        if node_name != first_name:
            # The way PVE reaches its other nodes: their host keys are in the cluster's file system.
            ssh = (f"-o BatchMode=yes -o HostKeyAlias={node_name} -o GlobalKnownHostsFile=none "
                   f"-o UserKnownHostsFile=/etc/pve/nodes/{node_name}/ssh_known_hosts")
            address = lab.node(node_name).address
            first.sh(f"ssh {ssh} root@{address} mkdir -p $(dirname {path}) && "
                     f"scp -q {ssh} {paths[first_name]} root@{address}:{path}", timeout=1800)
    log("test image ready: " + ", ".join(f"{n}:{p}" for n, p in paths.items()))


def build_image(lab, first, path, password):
    """Boots the cloud image once with cloud-init, which installs the agent and powers off, and keeps its disk."""
    image = lab.config["image"]
    log = lab.log
    first_name = first.name
    vmid = free_vmid(lab)
    work = path + ".prep"
    first.sh(f"mkdir -p $(dirname {work}) && curl -fsSL -o {work}.dl {shlex.quote(image['url'])} && "
             f"mv {work}.dl {work}.cloud.qcow2", timeout=1800)
    snippets = image["snippets"]["storage"]
    snippet = f"{snippets}:snippets/abr-m5-user-data.yaml"
    snippet_path = first.sh(f"pvesm path {snippet}").strip()
    first.sh(f"mkdir -p $(dirname {snippet_path}) && cat > {snippet_path}",
             stdin=USER_DATA % {"password": json.dumps(password)}, quiet=True)
    storage = image["import"][first_name]
    log(f"preparing the test image in VM {vmid} on {first_name}")
    first.sh(f"qm create {vmid} --name {NAME_PREFIX}image --memory 1024 --cores 2 --scsihw virtio-scsi-single "
             f"--scsi0 {lab.storages['qcow2']['name']}:0,import-from={work}.cloud.qcow2,discard=on "
             f"--ide2 {lab.storages['qcow2']['name']}:cloudinit --cicustom user={snippet} --ipconfig0 ip=dhcp "
             f"--net0 virtio,bridge={lab.config['bridge']} --agent 1 --serial0 socket --ostype l26", timeout=900)
    try:
        first.sh(f"qm start {vmid}")
        deadline = time.monotonic() + 900
        while first.sh(f"qm status {vmid}").split()[-1] != "stopped":
            if time.monotonic() > deadline:
                raise LabError(f"VM {vmid} did not power off after its first boot")
            time.sleep(10)
        disk = first.sh(f"pvesm path $(qm config {vmid} | sed -n 's/^scsi0: \\([^,]*\\).*/\\1/p')").strip()
        first.sh(f"qemu-img convert -O qcow2 -c {disk} {work} && mv {work} {path}", timeout=1800)
    finally:
        first.run(f"qm destroy {vmid} --purge 1", check=False)
        first.run(f"rm -f {work}.cloud.qcow2 {work} {snippet_path}", check=False)



def free_vmid(lab):
    low, high = lab.config["vmids"]
    taken = set(lab.vms())
    for vmid in range(low, high + 1):
        if vmid not in taken:
            return vmid
    raise LabError(f"no free VMID between {low} and {high}")


class TestVm:
    """A VM of the tests, known by VMID; its node is looked up each time, since VMs move."""

    def __init__(self, lab, vmid, name):
        self.lab = lab
        self.vmid = int(vmid)
        self.name = name
        self.expected = {}

    @property
    def node(self):
        return self.lab.node_of(self.vmid)

    @classmethod
    def create(cls, lab, tag, storage_key, node_name=None, data_gib=1, uefi=False, extra=""):
        """Makes a test VM named abr-m5-<tag> from the test image, its disks on one storage of the config."""
        storage = lab.storages[storage_key]
        node = lab.node(node_name or storage.get("node"))
        name = NAME_PREFIX + tag
        old = lab.vm_by_name(name)
        if old:
            destroy(lab, int(old["vmid"]))
        vmid = free_vmid(lab)
        image = lab.config["image"]
        source = f"{image['import'][node.name]}:import/{image['file']}"
        fmt = f",format={storage['format']}" if storage.get("format") else ""
        firmware = ""
        if uefi:
            firmware = (f"--bios ovmf --machine q35 --efidisk0 {storage['name']}:1,efitype=4m,pre-enrolled-keys=0{fmt} "
                        f"--tpmstate0 {storage['name']}:1,version=v2.0 ")
        lab.log(f"  creating VM {vmid} {name} on {node.name}, disks on {storage['name']}")
        node.sh(f"qm create {vmid} --name {name} --memory 1024 --cores 2 --scsihw virtio-scsi-single "
                f"--scsi0 {storage['name']}:0,import-from={source},discard=on{fmt} "
                f"--scsi1 {storage['name']}:{data_gib},discard=on{fmt} --boot order=scsi0 "
                f"--net0 virtio,bridge={lab.config['bridge']} --agent 1 --ostype l26 {firmware}{extra}", timeout=1800)
        return cls(lab, vmid, name)

    # Power

    def status(self):
        return self.node.pvesh("get", f"/nodes/{self.node.name}/qemu/{self.vmid}/status/current")

    def start(self, wait_agent=True):
        if self.status().get("status") != "running":
            self.node.sh(f"qm start {self.vmid}", timeout=300)
        if wait_agent:
            self.wait_agent()

    def wait_agent(self, timeout=300):
        deadline = time.monotonic() + timeout
        while self.node.run(f"qm agent {self.vmid} ping", check=False, quiet=True, timeout=60)[0] != 0:
            if time.monotonic() > deadline:
                raise LabError(f"the guest agent of VM {self.vmid} did not answer within {timeout} s")
            time.sleep(5)

    def shutdown(self):
        if self.status().get("status") == "running":
            if self.node.run(f"qm shutdown {self.vmid} --timeout 120", check=False, timeout=200)[0] != 0:
                self.node.sh(f"qm stop {self.vmid}", timeout=200)

    def config(self):
        return self.node.pvesh("get", f"/nodes/{self.node.name}/qemu/{self.vmid}/config")

    # Inside the guest

    def guest(self, script, **kwargs):
        return self.node.guest(self.vmid, script, **kwargs)

    def write(self, label, data_mib=64, files=2, seek_mib=None, drive="scsi1"):
        """Writes random blocks to a data disk and random files to the system disk, then syncs."""
        seek = seek_mib if seek_mib is not None else zlib.crc32(label.encode()) % 768
        self.guest(f"set -e; test -b {DISK_ID}{drive}; "
                   f"dd if=/dev/urandom of={DISK_ID}{drive} bs=1M count={data_mib} seek={seek} oflag=direct "
                   f"conv=fsync,notrunc status=none; mkdir -p {FILES}; for i in $(seq 1 {files}); do "
                   f"head -c $((1 + RANDOM % 8))M /dev/urandom > {FILES}/{label}-$i.bin; done; sync")

    def state(self):
        """The checksum of every data disk and the manifest of the files, as taken inside the guest."""
        _, out, _ = self.guest(f"set -e; sync; for disk in $(ls {DISK_ID}scsi* | grep -v -e -part -e 'scsi0$'); do "
                               f"echo disk ${{disk##*drive-}} $(dd if=$disk bs=4M iflag=direct status=none | "
                               f"sha256sum | cut -c1-64); done; cd {FILES} 2>/dev/null && "
                               f"sha256sum $(ls | sort) | sed 's/^/file /' || true")
        state = {"disks": {}, "files": {}}
        for line in out.splitlines():
            parts = line.split()
            if parts[:1] == ["disk"] and len(parts) == 3:
                state["disks"][parts[1]] = parts[2]
            elif parts[:1] == ["file"] and len(parts) == 3:
                state["files"][parts[2]] = parts[1]
        if not state["disks"]:
            raise LabError(f"VM {self.vmid} shows no data disk to the guest")
        return state

    def remember(self, point_label):
        """Takes the state that the next backup must hold, under a label of the test."""
        self.expected[point_label] = self.state()
        return self.expected[point_label]

    def network(self):
        """Whether the guest took an address over DHCP and opens a TCP connection to the probe of the config."""
        host, port = self.lab.config["network_probe"].rsplit(":", 1)
        code, out, _ = self.guest(f"for i in $(seq 1 30); do ip -4 -o addr show scope global | grep -q inet && break; "
                                  f"sleep 2; done; ip -4 -o addr show scope global | awk '{{print $4}}'; "
                                  f"timeout 5 bash -c '</dev/tcp/{host}/{port}' && echo probe-ok",
                                  check=False, timeout=120)
        return "probe-ok" in out, " ".join(out.split())


def destroy(lab, vmid):
    """Destroys a VM of the tests; refuses any VM whose name does not start with abr-m5-."""
    resource = lab.vm(vmid)
    if not resource:
        return
    if not str(resource.get("name", "")).startswith(NAME_PREFIX):
        raise LabError(f"refusing to destroy VM {vmid} {resource.get('name')}: not a VM of the tests")
    node = lab.node(resource["node"])
    node.run(f"qm unlock {vmid}", check=False)
    node.run(f"qm stop {vmid} --skiplock 1", check=False, timeout=200)
    node.sh(f"qm destroy {vmid} --purge 1 --skiplock 1", timeout=600)
    lab.log(f"  destroyed VM {vmid} {resource.get('name')}")


def check_restored(lab, vmid, expected, label, network=True, keep=False):
    """Boots a restored VM and checks inside it that its data disk and files are those of the backup."""
    resource = lab.vm(vmid)
    if not resource:
        raise CheckFailed(f"restored VM {vmid} is not in the cluster")
    vm = TestVm(lab, vmid, resource.get("name"))
    try:
        vm.start()
        state = vm.state()
        if state["disks"] != expected["disks"]:
            differ = sorted(d for d in set(state["disks"]) | set(expected["disks"])
                            if state["disks"].get(d) != expected["disks"].get(d))
            raise CheckFailed(f"{label}: data disks {differ} of VM {vmid} differ from the backup's")
        if state["files"] != expected["files"]:
            missing = sorted(set(expected["files"]) - set(state["files"]))
            changed = sorted(k for k in expected["files"] if k in state["files"]
                             and state["files"][k] != expected["files"][k])
            extra = sorted(set(state["files"]) - set(expected["files"]))
            raise CheckFailed(f"{label}: files of VM {vmid} differ: missing {missing}, changed {changed}, "
                              f"extra {extra}")
        if network:
            ok, addresses = vm.network()
            if not ok:
                raise CheckFailed(f"{label}: VM {vmid} booted but has no working network: {addresses}")
        lab.log(f"  {label}: VM {vmid} boots, its {len(state['disks'])} data disk(s) and {len(state['files'])} "
                f"files match"
                + (", network up" if network else ""))
    finally:
        if not keep:
            destroy(lab, vmid)
    return vm


def restored_vmid(lab, session, name):
    """The VMID of the VM a restore session made: the one its result names, or else the one with the new name."""
    result = session.get("result") if isinstance(session.get("result"), dict) else {}
    value = result.get("target_vm_id")
    if value and str(value).isdigit():
        return int(value)
    resource = lab.vm_by_name(name)
    if not resource:
        raise LabError(f"restore session {session.get('id')} left no VM named {name}")
    return int(resource["vmid"])
