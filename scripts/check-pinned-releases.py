#!/usr/bin/env python3
"""Compares the Terraform version the actions install with HashiCorp's newest release.

The deploy and preview actions install one pinned Terraform version. A weekly
scheduled workflow runs this script, so a newer release does not go unseen.

Usage:
    python3 -I scripts/check-pinned-releases.py --report PATH

The script writes a Markdown table to PATH, with the pinned version, the
newest release and when it was published.

Exit codes:
    0  The pin is the newest release.
    3  A newer release exists, or the newest release is older than the pin.
    1  An error: the pin or the release list could not be read or checked.
    2  A usage error.

The script trusts nothing it receives. Each version must be plain numbers
separated by dots, and each time must be a UTC time. Anything else stops the
script, so unchecked text never reaches the report.
"""

from __future__ import annotations

import argparse
import datetime
import json
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from email.message import Message
from pathlib import Path
from typing import IO

# The Terraform adapter, which holds the pinned version.
TERRAFORM_ADAPTER = Path(__file__).resolve().parent / "iac" / "tools" / "terraform" / "tool.sh"
# The line of the adapter that pins the version.
PIN_LINE_PATTERN = re.compile(r'readonly TOOL_DEFAULT_VERSION="([^"]*)"')

# HashiCorp's list of Terraform releases, newest first. 20 is the most it
# returns in one answer.
RELEASES_URL = "https://api.releases.hashicorp.com/v1/releases/terraform?limit=20"
# The largest answer the script reads. An answer of 20 releases was about
# 60 KB in December 2026.
MAX_ANSWER_BYTES = 1024 * 1024
# How long the script waits for HashiCorp's answer.
TIMEOUT_SECONDS = 30

# A plain release version: two to four numbers separated by dots.
VERSION_PATTERN = re.compile(r"[0-9]{1,9}(\.[0-9]{1,9}){1,3}")
# A UTC time as HashiCorp writes it, with an optional fraction of a second.
TIME_PATTERN = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,6})?Z")

# How long a release is public before the report calls it ready to adopt.
# Two weeks is long enough for most faulty releases to be found, withdrawn or
# replaced, and short enough not to hold back a fix for long. The report shows
# this as advice for the person who updates the pin; nothing enforces it.
WAITING_PERIOD = datetime.timedelta(days=14)

# The port an HTTPS address uses when it names none.
HTTPS_DEFAULT_PORT = 443

EXIT_CURRENT = 0
EXIT_ERROR = 1
EXIT_NEWER_OR_OLDER = 3


class CheckError(Exception):
    """A pin or an answer that the script cannot check."""


def parse_version(value: object) -> tuple[int, ...]:
    """Returns VALUE as a tuple of four integers, or raises CheckError."""
    if not isinstance(value, str) or not VERSION_PATTERN.fullmatch(value):
        raise CheckError("a version is not plain numbers separated by dots")
    numbers = tuple(int(part) for part in value.split("."))
    return numbers + (0,) * (4 - len(numbers))


def parse_time(value: object) -> datetime.datetime:
    """Returns VALUE as a UTC time, or raises CheckError."""
    if not isinstance(value, str) or not TIME_PATTERN.fullmatch(value):
        raise CheckError("a release time is not a UTC time")
    seconds = value[:19]
    try:
        parsed = datetime.datetime.strptime(seconds, "%Y-%m-%dT%H:%M:%S")
    except ValueError as error:
        raise CheckError("a release time is not a UTC time") from error
    return parsed.replace(tzinfo=datetime.timezone.utc)


def read_pin(adapter: Path) -> str:
    """Returns the version the adapter pins. It must pin exactly one."""
    try:
        lines = adapter.read_text(encoding="utf-8").splitlines()
    except OSError as error:
        raise CheckError(f"the Terraform adapter could not be read: {error.strerror}") from error
    pins = [match.group(1) for match in map(PIN_LINE_PATTERN.fullmatch, lines) if match]
    if len(pins) != 1:
        raise CheckError("the Terraform adapter does not pin exactly one version")
    parse_version(pins[0])
    return pins[0]


class SameHostRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Follows a redirect only over HTTPS to the host and port of the first request."""

    def redirect_request(
        self,
        req: urllib.request.Request,
        fp: IO[bytes] | None,
        code: int,
        msg: str,
        headers: Message,
        newurl: str,
    ) -> urllib.request.Request | None:
        old = urllib.parse.urlsplit(req.full_url)
        new = urllib.parse.urlsplit(urllib.parse.urljoin(req.full_url, newurl))
        if (
            new.scheme != "https"
            or new.hostname != old.hostname
            or (new.port or HTTPS_DEFAULT_PORT) != (old.port or HTTPS_DEFAULT_PORT)
        ):
            raise CheckError("HashiCorp's answer redirected to another host")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def build_opener() -> urllib.request.OpenerDirector:
    """Returns an opener that follows redirects only to the same host."""
    return urllib.request.build_opener(SameHostRedirectHandler())


def fetch_json(url: str, opener: urllib.request.OpenerDirector) -> object:
    """Returns the JSON answer at URL, read through OPENER."""
    if urllib.parse.urlsplit(url).scheme != "https":
        raise CheckError("the release list must be read over HTTPS")
    request = urllib.request.Request(url, headers={"Accept": "application/json"})
    try:
        with opener.open(request, timeout=TIMEOUT_SECONDS) as answer:
            body = answer.read(MAX_ANSWER_BYTES + 1)
    except (urllib.error.URLError, OSError) as error:
        raise CheckError("HashiCorp's release list could not be read") from error
    if len(body) > MAX_ANSWER_BYTES:
        raise CheckError("HashiCorp's answer is larger than the script reads")
    try:
        return json.loads(body)
    except (UnicodeDecodeError, json.JSONDecodeError) as error:
        raise CheckError("HashiCorp's answer is not JSON") from error


def newest_release(releases: object) -> tuple[str, datetime.datetime]:
    """Returns the highest version that is not a pre-release, and its time."""
    if not isinstance(releases, list):
        raise CheckError("HashiCorp's answer is not a list of releases")
    highest: tuple[tuple[int, ...], str, datetime.datetime] | None = None
    for release in releases:
        if not isinstance(release, dict) or not isinstance(release.get("is_prerelease"), bool):
            raise CheckError("a release in HashiCorp's answer has an unexpected shape")
        if release["is_prerelease"]:
            continue
        version = release.get("version")
        numbers = parse_version(version)
        published = parse_time(release.get("timestamp_created"))
        if highest is None or numbers > highest[0]:
            highest = (numbers, version, published)
    if highest is None:
        raise CheckError("HashiCorp's answer lists no release that is not a pre-release")
    return highest[1], highest[2]


def check(
    adapter: Path,
    opener: urllib.request.OpenerDirector,
    now: datetime.datetime,
) -> tuple[int, str]:
    """Returns the exit code and the Markdown report."""
    pinned = read_pin(adapter)
    newest, published = newest_release(fetch_json(RELEASES_URL, opener))
    waited = "yes" if now - published >= WAITING_PERIOD else "no"
    if parse_version(newest) > parse_version(pinned):
        code, result = EXIT_NEWER_OR_OLDER, "A newer Terraform release exists."
    elif parse_version(newest) < parse_version(pinned):
        code, result = EXIT_NEWER_OR_OLDER, "HashiCorp's newest release is older than the pin."
    else:
        code, result = EXIT_CURRENT, "The pin is HashiCorp's newest release."
    report = "\n".join(
        [
            "| Tool | Pinned | Newest release | Published (UTC) | Waiting period passed |",
            "| --- | --- | --- | --- | --- |",
            f"| Terraform | {pinned} | {newest} | {published:%Y-%m-%d %H:%M} | {waited} |",
            "",
            result,
            "",
        ]
    )
    return code, report


def main(
    argv: list[str] | None = None,
    opener: urllib.request.OpenerDirector | None = None,
    now: datetime.datetime | None = None,
) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--report", required=True, type=Path, help="the file to write the Markdown report to")
    args = parser.parse_args(argv)
    try:
        code, report = check(
            TERRAFORM_ADAPTER,
            opener or build_opener(),
            now or datetime.datetime.now(datetime.timezone.utc),
        )
        args.report.write_text(report, encoding="utf-8")
    except CheckError as error:
        print(f"Error: {error}.", file=sys.stderr)
        return EXIT_ERROR
    except OSError as error:
        print(f"Error: the report could not be written: {error.strerror}.", file=sys.stderr)
        return EXIT_ERROR
    print(report, end="")
    return code


if __name__ == "__main__":
    sys.exit(main())
