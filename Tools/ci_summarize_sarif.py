#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Summarize CodeQL SARIF files to stdout and optionally append to GITHUB_STEP_SUMMARY."""

from __future__ import annotations

import glob
import json
import os
import sys


def main() -> int:
    sarif_dir = sys.argv[1] if len(sys.argv) > 1 else os.environ["SARIF_DIR"]
    lang = sys.argv[2] if len(sys.argv) > 2 else os.environ["LANG_NAME"]

    files = sorted(glob.glob(os.path.join(sarif_dir, "*.sarif")))
    if not files:
        print(f"No SARIF files generated for {lang} under {sarif_dir}")
        return 0

    findings: list[tuple[str, str, str, str]] = []
    for path in files:
        with open(path, "r", encoding="utf-8") as fh:
            data = json.load(fh)
        for run in data.get("runs", []):
            for res in run.get("results", []):
                rule_id = res.get("ruleId", "unknown")
                level = res.get("level", "warning")
                msg = (res.get("message") or {}).get("text", "").replace("\n", " ")
                locs = res.get("locations") or []
                loc_str = "unknown"
                if locs:
                    phys = locs[0].get("physicalLocation") or {}
                    uri = (phys.get("artifactLocation") or {}).get("uri", "unknown")
                    line = (phys.get("region") or {}).get("startLine", 0)
                    loc_str = f"{uri}:{line}"
                findings.append((rule_id, level, loc_str, msg))

    print(f"CodeQL ({lang}) SARIF results: {len(findings)} alert(s)")
    for rule_id, level, loc_str, msg in findings:
        print(f"  - [{level}] {rule_id} @ {loc_str}: {msg}")

    summary_path = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary_path:
        with open(summary_path, "a", encoding="utf-8") as out:
            out.write(f"### CodeQL ({lang}) — {len(findings)} alert(s)\n\n")
            if findings:
                out.write("| Rule | Level | Location | Message |\n| :--- | :--- | :--- | :--- |\n")
                for rule_id, level, loc_str, msg in findings:
                    safe_msg = msg.replace("|", "\\|")
                    out.write(f"| `{rule_id}` | `{level}` | `{loc_str}` | {safe_msg} |\n")
            else:
                out.write("No alerts reported.\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
