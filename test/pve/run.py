#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright © 2026 Norvitex OÜ (AltaStor.com)
#
# Runs the end-to-end test cases against the test cluster and the backup server, see README.md:
#
#   run.py --list                    the cases and their tags
#   run.py --prepare-image           makes the test image on the nodes, once
#   run.py storage-lvmthin backup    the cases named, or all cases of the tags named
#   run.py all                       every case
#
# Each case makes its own VMs and jobs and removes its VMs at the end; --keep leaves them for a look.

import argparse
import json
import os
import sys
import time
import traceback

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import cases  # noqa: E402  (registers the cases)
from lab import CheckFailed, Lab, LabError, Log  # noqa: E402
from testvm import prepare_image  # noqa: E402


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    parser = argparse.ArgumentParser(description="End-to-end tests of AltaStor for Proxmox VE")
    parser.add_argument("names", nargs="*", help="cases or tags to run; all runs every case")
    parser.add_argument("--config", default=os.environ.get("ABR_M5_CONFIG", os.path.join(here, "lab.json")))
    parser.add_argument("--list", action="store_true", help="list the cases")
    parser.add_argument("--prepare-image", action="store_true", help="make the test image on the nodes")
    parser.add_argument("--force", action="store_true", help="with --prepare-image: make it again")
    parser.add_argument("--keep", action="store_true", help="leave the VMs of each case in place")
    args = parser.parse_args()

    if args.list:
        for case in cases.REGISTRY.values():
            print(f"{case.name:28} {' '.join(case.tags):30} {case.title}")
        return 0

    with open(args.config, encoding="utf-8") as handle:
        results_root = json.load(handle).get("results") or os.path.join(here, "results")
    run_dir = os.path.join(results_root, time.strftime("%Y%m%d-%H%M%S") + f"-{os.getpid()}")
    os.makedirs(run_dir, exist_ok=True)
    log = Log(os.path.join(run_dir, "run.log"))
    lab = Lab(args.config, log)
    lab.keep = args.keep

    if args.prepare_image:
        password = os.environ.get("M5_GUEST_PASSWORD")
        if not password:
            raise SystemExit("Set M5_GUEST_PASSWORD to the root password the test image gets, for its console")
        prepare_image(lab, password, force=args.force)
        return 0

    selected = cases.select(args.names)
    if not selected:
        parser.error("no case selected; see --list")
    log(f"{len(selected)} case(s), log in {run_dir}")
    results = []
    for case in selected:
        log(f"=== {case.name}: {case.title}")
        started = time.monotonic()
        try:
            notes = case.run(lab) or []
            outcome, reason = "PASS", ""
        except CheckFailed as exc:
            outcome, reason, notes = "FAIL", str(exc), []
        except (LabError, Exception) as exc:  # noqa: BLE001  (a broken case must not stop the others)
            outcome, reason, notes = "ERROR", f"{type(exc).__name__}: {exc}", []
            log.detail(traceback.format_exc())
        minutes = (time.monotonic() - started) / 60
        log(f"=== {case.name}: {outcome} in {minutes:.1f} min" + (f": {reason}" if reason else ""))
        results.append({"case": case.name, "outcome": outcome, "minutes": round(minutes, 1), "reason": reason,
                        "notes": notes})
        with open(os.path.join(run_dir, "results.json"), "w", encoding="utf-8") as handle:
            json.dump(results, handle, indent=2)

    log("")
    for result in results:
        log(f"{result['outcome']:5} {result['case']:28} {result['minutes']:5.1f} min  {result['reason'][:150]}")
    failed = [r for r in results if r["outcome"] != "PASS"]
    log(f"{len(results) - len(failed)} of {len(results)} passed")
    if lab.abr.stalls:
        log(f"{len(lab.abr.stalls)} backup(s) failed on a repository stall and ran again, see results.json")
        with open(os.path.join(run_dir, "results.json"), "w", encoding="utf-8") as handle:
            json.dump({"cases": results, "stalls": lab.abr.stalls}, handle, indent=2)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
