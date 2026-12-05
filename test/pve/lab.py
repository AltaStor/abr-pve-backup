# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
# The test lab: the PVE nodes reached as root over SSH, the backup server reached through its abr CLI, and the log of
# a test run. Secrets come from the environment only: PVE_ROOT_PASSWORD for the nodes.

import json
import os
import shlex
import subprocess
import threading
import time

import paramiko


class LabError(Exception):
    pass


class CheckFailed(Exception):
    """A check of a test case did not hold."""


class Log:
    """Timestamped lines on the terminal and in the run's log file."""

    def __init__(self, path=None):
        self.file = open(path, "a", encoding="utf-8") if path else None
        self.lock = threading.Lock()
        self.prefix = ""

    def __call__(self, message):
        line = f"{time.strftime('%H:%M:%S')} {self.prefix}{message}"
        with self.lock:
            print(line, flush=True)
            if self.file:
                self.file.write(line + "\n")
                self.file.flush()

    def detail(self, message):
        """A line for the log file only, such as a command's full output."""
        if self.file:
            with self.lock:
                for line in str(message).rstrip().splitlines():
                    self.file.write(f"{time.strftime('%H:%M:%S')}   | {line}\n")
                self.file.flush()


class Node:
    """A PVE node, reached as root with the password from PVE_ROOT_PASSWORD."""

    def __init__(self, name, address, log):
        self.name = name
        self.address = address
        self.log = log
        self.client = None

    def connect(self):
        password = os.environ.get("PVE_ROOT_PASSWORD")
        if not password:
            raise LabError("Set PVE_ROOT_PASSWORD to the password of root@pam on the nodes")
        client = paramiko.SSHClient()
        client.set_missing_host_key_policy(paramiko.AutoAddPolicy())
        client.connect(self.address, username="root", password=password, timeout=20, look_for_keys=False,
                       allow_agent=False)
        client.get_transport().set_keepalive(30)
        self.client = client

    def run(self, command, check=True, timeout=900, stdin=None, quiet=False):
        """Runs a shell command as root and returns (exit code, stdout, stderr)."""
        for attempt in (1, 2):
            try:
                if self.client is None or not self.client.get_transport() or \
                        not self.client.get_transport().is_active():
                    self.connect()
                channel = self.client.get_transport().open_session(timeout=30)
                break
            except (paramiko.SSHException, OSError) as exc:
                self.client = None
                if attempt == 2:
                    raise LabError(f"{self.name}: cannot open an SSH session: {exc}") from exc
        channel.settimeout(timeout)
        channel.exec_command(command)
        if stdin is not None:
            channel.sendall(stdin.encode() if isinstance(stdin, str) else stdin)
        channel.shutdown_write()
        out, err = bytearray(), bytearray()
        deadline = time.monotonic() + timeout
        while True:
            if channel.recv_ready():
                out += channel.recv(65536)
            elif channel.recv_stderr_ready():
                err += channel.recv_stderr(65536)
            elif channel.exit_status_ready() and not channel.recv_ready() and not channel.recv_stderr_ready():
                break
            elif time.monotonic() > deadline:
                channel.close()
                raise LabError(f"{self.name}: command timed out after {timeout} s: {command[:200]}")
            else:
                time.sleep(0.05)
        rc = channel.recv_exit_status()
        channel.close()
        out, err = out.decode(errors="replace"), err.decode(errors="replace")
        if not quiet:
            self.log.detail(f"[{self.name}] $ {command[:400]}\n-> {rc}\n{out[-3000:]}{err[-3000:]}")
        if check and rc != 0:
            raise LabError(f"{self.name}: `{command[:200]}` exited with {rc}: {(err or out).strip()[-800:]}")
        return rc, out, err

    def put(self, local_path, remote_path):
        """Copies a file to the node over SFTP."""
        if self.client is None:
            self.connect()
        sftp = self.client.open_sftp()
        try:
            sftp.put(local_path, remote_path)
        finally:
            sftp.close()

    def tasks(self, typefilter, vmid=None, limit=20):
        params = {"typefilter": typefilter, "limit": limit}
        if vmid:
            params["vmid"] = vmid
        return self.pvesh("get", f"/nodes/{self.name}/tasks", **params) or []

    def leftovers(self):
        """What a run must not leave behind on the node: attached NBD devices, nbdkit and abr-nbd-tool processes,
        SMB mounts in any mount namespace, files in /run/abr other than the lock and the folders of mounts and device
        records, and records of attached devices."""
        out = self.sh("for f in /sys/block/nbd*/pid; do [ -e $f ] && echo device ${f%/pid}; done; "
                      "pgrep -a -x nbdkit | sed 's/^/process /'; pgrep -a -x abr-nbd-tool | "
                      "sed 's/^/process /'; grep -l ' cifs ' /proc/[0-9]*/mountinfo 2>/dev/null | "
                      "sed 's/^/mount /'; ls -A /run/abr 2>/dev/null | grep -v -x -e mnt -e nbd -e nbd-devices.lock | "
                      "sed 's/^/file /'; ls -A /run/abr/nbd 2>/dev/null | sed 's/^/record /'; true", quiet=True)
        return [line for line in out.splitlines() if line.strip()]

    def sh(self, command, **kwargs):
        """Runs a command that must succeed and returns its stdout."""
        return self.run(command, **kwargs)[1]

    def pvesh(self, method, path, **params):
        args = " ".join(f"--{k.replace('_', '-')} {shlex.quote(str(v))}" for k, v in params.items())
        out = self.sh(f"pvesh {method} {shlex.quote(path)} {args} --output-format json", quiet=True)
        return json.loads(out) if out.strip() else None

    def guest(self, vmid, script, timeout=300, check=True):
        """Runs a bash script inside the guest through the QEMU guest agent; returns (exit code, stdout, stderr)."""
        rc, out, _ = self.run(f"qm guest exec {vmid} --timeout {timeout} -- bash -c {shlex.quote(script)}",
                              check=False, timeout=timeout + 60, quiet=True)
        try:
            result = json.loads(out)
        except ValueError:
            raise LabError(f"guest agent of VM {vmid} on {self.name} did not answer: {out.strip()[-300:]}") from None
        if not result.get("exited"):
            raise LabError(f"command in VM {vmid} did not end within {timeout} s")
        code = int(result.get("exitcode", -1))
        gout, gerr = result.get("out-data", ""), result.get("err-data", "")
        self.log.detail(f"[{self.name} VM {vmid}] $ {script[:300]}\n-> {code}\n{gout[-2000:]}{gerr[-2000:]}")
        if check and code != 0:
            raise LabError(f"command in VM {vmid} exited with {code}: {(gerr or gout).strip()[-500:]}")
        return code, gout, gerr


class Abr:
    """The backup server, through its abr CLI with JSON output."""

    def __init__(self, cli, log):
        self.cli = cli
        self.log = log
        self.stalls = []

    def run(self, *args, env=None, check=True, timeout=1800):
        command = [self.cli, "--output", "json", *[str(a) for a in args]]
        full_env = dict(os.environ, **(env or {}))
        proc = subprocess.run(command, capture_output=True, text=True, env=full_env, timeout=timeout)
        if proc.returncode != 0 and "Not authenticated" in proc.stdout + proc.stderr and args[:1] != ("auth",):
            self.login()
            proc = subprocess.run(command, capture_output=True, text=True, env=full_env, timeout=timeout)
        self.log.detail(f"$ abr {' '.join(shlex.quote(str(a)) for a in args)}\n-> {proc.returncode}\n"
                        f"{proc.stdout[-4000:]}\n{_cli_errors(proc.stderr)[-2000:]}")
        if check and proc.returncode != 0:
            raise LabError(f"abr {' '.join(map(str, args[:3]))} failed ({proc.returncode}): "
                           f"{(_cli_errors(proc.stderr) or proc.stdout).strip()[-800:]}")
        text = proc.stdout.strip()
        if not text:
            return {"returncode": proc.returncode, "stderr": _cli_errors(proc.stderr)}
        try:
            data = json.loads(text)
        except ValueError:
            data = {"text": text}
        if isinstance(data, dict):
            data.setdefault("returncode", proc.returncode)
            data.setdefault("stderr", _cli_errors(proc.stderr))
        return data

    def login(self):
        """Signs in again when the CLI's session ran out, as ABR_USER with ABR_PASSWORD."""
        if not os.environ.get("ABR_PASSWORD"):
            raise LabError("the abr CLI is signed out; set ABR_USER and ABR_PASSWORD to sign in again")
        proc = subprocess.run([self.cli, "auth", "login", "--name", os.environ.get("ABR_USER", "admin")],
                              capture_output=True, text=True, timeout=120)
        if proc.returncode != 0:
            raise LabError(f"abr auth login failed: {_cli_errors(proc.stderr)[-500:]}")

    def items(self, *args):
        data = self.run(*args)
        return data.get("items", []) if isinstance(data, dict) else data

    # Jobs

    def job(self, name):
        for job in self.items("job", "list"):
            if job.get("name") == name:
                return job
        return None

    def create_job(self, name, vm, repository, *extra, env=None):
        if self.job(name):
            self.run("job", "delete", "--name", name, "--yes")
        args = ["job", "create", "--name", name, "--inventory", self.inventory, "--vm", vm, "--repository",
                repository, "--retention-days", 30, "--active-full-schedule", "monthly", "--active-full-day-of-month",
                1, "--active-full-time", "02:00", *extra]
        result = self.run(*args, env=env, check=False)
        for attempt in range(4):
            if not (result.get("returncode") and "vm_not_found" in json.dumps(result)):
                break
            # The cluster's resource list, which the rescan reads, shows a new VM some seconds after it is made.
            time.sleep(10 * attempt)
            self.rescan()
            result = self.run(*args, env=env, check=False)
        if result.get("returncode"):
            raise LabError(f"abr job create {name} failed: {json.dumps(result.get('error') or result)[:600]}")
        return self.job(name)

    def rescan(self):
        """Reads the inventory's VMs again, so that VMs made since are known."""
        self.run("inventory", "rescan", "--name", self.inventory, timeout=600)

    def start_job(self, name, full=False, synthetic=False):
        args = ["job", "start", "--name", name]
        if full:
            args.append("--full")
        if synthetic:
            args.append("--synthetic")
        sessions = self.run(*args).get("items") or []
        if len(sessions) != 1:
            raise LabError(f"job {name} started {len(sessions)} sessions, expected one")
        return sessions[0]["id"]

    # Sessions

    def session(self, session_id):
        return self.run("session", "info", "--id", session_id)

    def wait(self, session_id, timeout=3600, until=None):
        """Waits until the session ends, or until(session) holds; returns the session."""
        deadline = time.monotonic() + timeout
        last_message = None
        while True:
            session = self.session(session_id)
            message = f"{session.get('state')} {session.get('progress')}% {session.get('message') or ''}"[:160]
            if message != last_message:
                self.log.detail(f"session {session_id[:8]}: {message}")
                last_message = message
            if session.get("state") in ("completed", "failed", "stopped", "canceled"):
                return session
            if until and until(session):
                return session
            if time.monotonic() > deadline:
                raise LabError(f"session {session_id} did not end within {timeout} s")
            time.sleep(3)

    def run_job(self, name, full=False, synthetic=False, expect="completed", timeout=3600):
        session_id = self.start_job(name, full=full, synthetic=synthetic)
        session = self.wait(session_id, timeout=timeout)
        self.log(f"  job {name}: {session.get('state')}, {session.get('resolved_backup_type')} "
                 f"({session.get('resolved_backup_reason')})")
        if session.get("state") == "failed" and expect == "completed" and is_stall(session):
            # The lab's route to the repository stalls now and then; a run that failed on it is run once more.
            self.stalls.append({"session": session_id, "failure": session_failure(session)[:300]})
            self.log(f"  job {name}: failed on a repository stall, running it again")
            session = self.wait(self.start_job(name, full=full, synthetic=synthetic), timeout=timeout)
            self.log(f"  job {name}: {session.get('state')}, {session.get('resolved_backup_type')} "
                     f"({session.get('resolved_backup_reason')})")
        if expect and session.get("state") != expect:
            raise CheckFailed(f"job {name} ended {session.get('state')}, expected {expect}: "
                              f"{session_failure(session)}")
        return session

    # Restore points

    def points(self, job_name, vm_name=None):
        """The restore points of the backups of the job that has this name now, oldest first; a job of an earlier
        run under the same name has another ID."""
        job = self.job(job_name)
        if not job:
            raise LabError(f"there is no job {job_name}")
        points = []
        for chain in self.items("backup", "list"):
            if (chain.get("job") or {}).get("id") != job["id"]:
                continue
            if vm_name and f"/ {vm_name} /" not in chain.get("name", ""):
                continue
            points.extend(chain.get("restore_points") or [])
        return sorted(points, key=lambda p: p.get("created_at") or "")

    def restore(self, point_id, *args, env=None, expect="completed", timeout=3600, wait=True):
        result = self.run("restore", "start", "--restore-point", point_id, *args, env=env)
        session_id = result.get("restore_session_id")
        if not session_id:
            raise LabError(f"restore of {point_id} started no session: {result}")
        if not wait:
            return session_id
        session = self.wait(session_id, timeout=timeout)
        self.log(f"  restore {point_id[:8]}: {session.get('state')}")
        if expect and session.get("state") != expect:
            raise CheckFailed(f"restore ended {session.get('state')}, expected {expect}: {session_failure(session)}")
        return session


def is_stall(session):
    """Whether a session failed because the repository did not answer in time."""
    text = session_failure(session)
    return "curlCode: 28" in text or "Timeout was reached" in text


def session_failure(session):
    """The error lines of a session, for a failure message."""
    messages = [entry.get("message", "") for entry in session.get("logs") or []
                if str(entry.get("level", "")).lower() in ("error", "warning")]
    return "; ".join(messages[-4:]) or str(session.get("message") or session.get("result") or "")


def session_text(session):
    """The whole log of a session as one text, for checks of what it says."""
    return "\n".join(str(entry.get("message", "")) for entry in session.get("logs") or [])


def _cli_errors(stderr):
    return "\n".join(line for line in (stderr or "").splitlines() if "log directory" not in line)


class Lab:
    def __init__(self, config_path, log):
        with open(config_path, encoding="utf-8") as handle:
            self.config = json.load(handle)
        self.log = log
        self.nodes = {name: Node(name, address, log) for name, address in self.config["nodes"].items()}
        self.abr = Abr(self.config["abr_cli"], log)
        self.abr.inventory = self.config["inventory"]
        self.storages = self.config["storages"]

    def server(self, action):
        """Stops or starts the backup server with the commands of the config; start waits until its API answers."""
        command = self.config["server"][action]
        self.log(f"  backup server: {action}")
        subprocess.run(command, shell=True, check=True, timeout=120, stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL)
        if action == "start":
            deadline = time.monotonic() + 180
            while self.abr.run("system", "version", check=False).get("returncode"):
                if time.monotonic() > deadline:
                    raise LabError("the backup server did not answer within 180 s of its start")
                time.sleep(3)

    def age_points(self, point_ids, days):
        """Moves restore points back in time in the backup server's catalog, so that retention finds them expired.
        Only for a lab: it needs the catalog's MongoDB in `catalog` of the config, and pymongo."""
        catalog = self.config.get("catalog")
        if not catalog:
            raise LabError("aging restore points needs `catalog` in the config")
        from datetime import datetime, timedelta
        from pymongo import MongoClient
        points = MongoClient(catalog["mongodb"])[catalog["database"]]["backups"]
        for point_id in point_ids:
            point = points.find_one({"id": point_id})
            if not point:
                raise LabError(f"restore point {point_id} is not in the catalog")
            older = (datetime.fromisoformat(point["created_at"]) - timedelta(days=days)).isoformat()
            points.update_one({"id": point_id}, {"$set": {"created_at": older, "origin.created_at": older}})
        self.log(f"  aged {len(point_ids)} restore point(s) by {days} days in the catalog")

    def node(self, name=None):
        return self.nodes[name] if name else next(iter(self.nodes.values()))

    def other_node(self, name):
        return next(node for node in self.nodes.values() if node.name != name)

    def storage_node(self, storage_key):
        """The node a storage belongs to; a shared storage is on the first node."""
        storage = self.storages[storage_key]
        return self.node(storage.get("node"))

    def repository(self, key):
        return self.config["repositories"][key]

    def vms(self):
        """Every VM of the cluster as {vmid: resource}, from each node's own list, which the cluster's resource list
        lags behind."""
        vms = {}
        for node in self.nodes.values():
            for resource in node.pvesh("get", f"/nodes/{node.name}/qemu") or []:
                vms[int(resource["vmid"])] = dict(resource, node=node.name)
        return vms

    def vm(self, vmid):
        return self.vms().get(int(vmid))

    def vm_by_name(self, name):
        found = [r for r in self.vms().values() if r.get("name") == name]
        if len(found) > 1:
            raise LabError(f"{len(found)} VMs are named {name}")
        return found[0] if found else None

    def node_of(self, vmid):
        resource = self.vm(vmid)
        if not resource:
            raise LabError(f"VM {vmid} is not in the cluster")
        return self.node(resource["node"])
