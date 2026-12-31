#!/usr/bin/env python3
"""Writes the text of the issue that the weekly scheduled check opens.

Usage:
    python3 -I scripts/scheduled-check-report.py --releases PATH \\
        --releases-code N --audit PATH --audit-code N --run-url URL \\
        --output PATH

--releases is the table that check-pinned-releases.py wrote, and
--releases-code its exit code. --audit is the JSON file that pip-audit wrote,
and --audit-code its exit code. A check that failed may not have written its
file, and the text then says that the check gave no result. The table must
exist when --releases-code is 3.

The script prints one word, the result:
    clean     Both checks finished and found nothing. The output file is empty.
    findings  Both checks finished, and at least one found something.
    partial   At least one check did not finish. The text says which one, and
              shows what the script could read.

Unless the result is clean, the last line of the output file is a hidden
marker, a digest of the findings. The marker stays the same from week to week
until a finding changes, so the workflow does not report the same findings as
a change. It leaves out the newest version of Terraform and when that was
published, but covers whether a newer release exists and whether its waiting
period has passed.

Exit codes:
    0  The output file was written.
    1  The table or the output file could not be read or written.
    2  A usage error.

From the audit file, the script copies only package names, versions and
vulnerability IDs that have the expected form. When the file holds anything
else, the text says that the audit did not finish, and the log says why. The
release table is copied as it is: check-pinned-releases.py checks the values
it writes there.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
from pathlib import Path

# The exit codes of check-pinned-releases.py after which its table exists.
RELEASE_IS_CURRENT = 0
RELEASE_IS_NEWER_OR_OLDER = 3

# The exit codes of pip-audit. It also exits with 1 on an error, and then
# writes no file.
AUDIT_FOUND_NOTHING = 0
AUDIT_FOUND_SOMETHING = 1

PACKAGE_PATTERN = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,99}")
VERSION_PATTERN = re.compile(r"[0-9][A-Za-z0-9.+!_-]{0,49}")
# An ID such as PYSEC-2026-1473, GHSA-h5c8-rqwp-cp95 or CVE-2024-22195.
VULNERABILITY_PATTERN = re.compile(r"[A-Z][A-Z0-9]{1,15}-[A-Za-z0-9-]{1,40}")
# A row of the release table: the tool and its pinned version, then the
# newest version and when it was published.
NEWEST_AND_TIME_PATTERN = re.compile(r"^(\| [A-Za-z]+ \| [0-9.]+ \|) [0-9.]+ \| [0-9: -]+ \|", re.MULTILINE)

RELEASES_NOT_COMPARED = (
    "The pinned Terraform version could not be compared with HashiCorp's newest release. The log of the run says why."
)
AUDIT_NOT_FINISHED = (
    "The audit of `pins/cli-requirements.txt` did not finish, so this result may leave out a vulnerability. "
    "The log of the run says why."
)


def matching(value: object, pattern: re.Pattern[str]) -> str:
    """Returns VALUE, or raises ValueError when it is not text of the form PATTERN."""
    if not isinstance(value, str) or not pattern.fullmatch(value):
        raise ValueError
    return value


def read_audit(audit: Path, code: int) -> tuple[list[str], str]:
    """Returns one table row for each vulnerability that pip-audit found, and
    why the audit did not finish, or an empty text when it did."""
    try:
        packages = json.loads(audit.read_text(encoding="utf-8"))["dependencies"]
    except (OSError, ValueError, LookupError, TypeError):
        return [], "pip-audit wrote no file that the script can read"
    if not isinstance(packages, list) or not packages:
        return [], "pip-audit's file lists no packages"
    rows: set[str] = set()
    problem = ""
    for number, package in enumerate(packages, start=1):
        try:
            for vulnerability in package["vulns"]:
                name = matching(package["name"], PACKAGE_PATTERN)
                version = matching(package["version"], VERSION_PATTERN)
                rows.add(f"| {name} | {version} | {matching(vulnerability['id'], VULNERABILITY_PATTERN)} |")
        except (ValueError, LookupError, TypeError):
            problem = f"package {number} in pip-audit's file has an unexpected form"
    if not problem and code != (AUDIT_FOUND_SOMETHING if rows else AUDIT_FOUND_NOTHING):
        problem = f"pip-audit's exit code {code} does not match its file"
    return sorted(rows), problem


def audit_text(audit: Path, code: int) -> str:
    """Returns what the audit found, or an empty text when it found nothing."""
    rows, problem = read_audit(audit, code)
    parts: list[str] = []
    if rows:
        table = "\n".join(["| Package | Version | Vulnerability |", "| --- | --- | --- |", *rows])
        parts.append(f"These packages in `pins/cli-requirements.txt` have a known vulnerability:\n\n{table}")
    if problem:
        print(f"The audit did not finish: {problem}.", file=sys.stderr)
        parts.append(AUDIT_NOT_FINISHED)
    return "\n\n".join(parts)


def releases_text(releases: Path, code: int) -> str:
    """Returns the release table, or an empty text when the pin is current."""
    if code == RELEASE_IS_CURRENT:
        return ""
    if code != RELEASE_IS_NEWER_OR_OLDER:
        return RELEASES_NOT_COMPARED
    return releases.read_text(encoding="utf-8").strip()


def marker(findings: str) -> str:
    """Returns the hidden line that identifies FINDINGS."""
    kept = NEWEST_AND_TIME_PATTERN.sub(r"\1", findings)
    return f"<!-- findings {hashlib.sha256(kept.encode()).hexdigest()} -->"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--releases", required=True, type=Path, help="the table that check-pinned-releases.py wrote")
    parser.add_argument("--releases-code", required=True, type=int, help="the exit code of check-pinned-releases.py")
    parser.add_argument("--audit", required=True, type=Path, help="the JSON file that pip-audit wrote")
    parser.add_argument("--audit-code", required=True, type=int, help="the exit code of pip-audit")
    parser.add_argument("--run-url", required=True, help="the address of the workflow run")
    parser.add_argument("--output", required=True, type=Path, help="the file to write the text to")
    args = parser.parse_args()
    try:
        sections = {
            "Known vulnerabilities": audit_text(args.audit, args.audit_code),
            "Terraform release": releases_text(args.releases, args.releases_code),
        }
        findings = "\n\n".join(f"## {title}\n\n{text}" for title, text in sections.items() if text)
        unfinished = any(notice in findings for notice in (AUDIT_NOT_FINISHED, RELEASES_NOT_COMPARED))
        text = f"{findings}\n\nSee the run: {args.run_url}\n\n{marker(findings)}\n" if findings else ""
        args.output.write_text(text, encoding="utf-8")
    except OSError as error:
        print(f"Error: a file could not be read or written: {error}.", file=sys.stderr)
        return 1
    print("partial" if unfinished else "findings" if findings else "clean")
    return 0


if __name__ == "__main__":
    sys.exit(main())
